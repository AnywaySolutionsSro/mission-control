import Darwin
import Foundation
import Synchronization

/// Whether the check running in this task was forced on a busy Studio: its process then runs
/// at background priority (`CheckProcessRunner`).
enum CheckPriority {
    @TaskLocal static var isBackground = false
}

/// The process groups of the checks running now, so that quitting can end them all. Once
/// `killAll()` has run the set is closed: no check starts after it.
final class ProcessGroups: Sendable {
    private let state = Mutex<(live: Set<pid_t>, closed: Bool)>(([], false))

    var count: Int { state.withLock { $0.live.count } }
    var isClosed: Bool { state.withLock { $0.closed } }

    /// Adds a group that just started. False when the set was closed meanwhile: the caller
    /// then kills the group at once.
    func insert(_ pid: pid_t) -> Bool {
        state.withLock { current in
            guard !current.closed else { return false }
            current.live.insert(pid)
            return true
        }
    }

    /// Called before the leader is collected, so `killAll` never signals a reused id.
    func remove(_ pid: pid_t) { state.withLock { _ = $0.live.remove(pid) } }

    /// Closes the set and sends SIGKILL to every live group, under the lock.
    func killAll() {
        state.withLock { current in
            current.closed = true
            for pid in current.live { killpg(pid, SIGKILL) }
        }
    }
}

/// The fixed environment and folder a check runs in (spec §17.1): nothing is inherited from
/// the app but the proxy settings. `HOMEBREW_NO_AUTO_UPDATE` keeps `brew outdated` from
/// updating Homebrew first, so its answer reflects Homebrew's last update.
enum CheckEnvironment {
    static let path = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    static let lang = "en_US.UTF-8"
    static let homebrew = ["HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ANALYTICS": "1", "HOMEBREW_NO_ENV_HINTS": "1"]
    /// Passed through from the host, in either case, so checks work behind a proxy.
    static let proxies = ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY"].flatMap { [$0, $0.lowercased()] }
    /// A proxy value longer than this, or holding NUL, is not passed.
    static let maxProxyBytes = 4096
    /// The file that marks the folder as the checks' own: only such a folder is emptied.
    static let marker = ".octopod-initiative"

    static func fixed(home: String, user: String, temporary: String, host: [String: String] = [:]) -> [String: String] {
        let passed = host.filter { proxies.contains($0.key) && $0.value.utf8.count <= maxProxyBytes && !$0.value.utf8.contains(0) }
        let base = ["HOME": home, "PATH": path, "LANG": lang, "USER": user, "TMPDIR": temporary]
        // An added name never replaces one set before it.
        return (Array(homebrew) + Array(passed)).reduce(into: base) { environment, pair in
            environment[pair.key] = environment[pair.key] ?? pair.value
        }
    }

    /// Makes `folder` the checks' empty working folder: created with mode 0700 and the marker
    /// when missing, and refused unless it is a real folder (not a link) of this user. A
    /// folder with the marker is emptied but for it; an empty one gets the marker; a folder
    /// holding anything else without the marker is refused and left as it is.
    static func prepare(_ folder: URL) throws {
        let path = folder.path(percentEncoded: false)
        let files = FileManager.default
        if !files.fileExists(atPath: path) {
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid(), chmod(path, 0o700) == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let entries = try files.contentsOfDirectory(atPath: path)
        guard entries.isEmpty || entries.contains(marker) else { throw CocoaError(.fileWriteNoPermission) }
        for entry in entries where entry != marker {
            try files.removeItem(atPath: path + "/" + entry)
        }
        try Data().write(to: folder.appendingPathComponent(marker))
    }
}

/// The output of a running command as it arrives: which pipe (`stdout` or `stderr`) and
/// the bytes, in the order they were read. Called from the pipes' reader threads.
typealias OutputHandler = @Sendable (OutputPipe, Data) -> Void

enum OutputPipe: Sendable { case stdout, stderr }

/// A runner that can also hand over a command's output while it runs.
protocol StreamingProcessRunning: ProcessRunning {
    func run(_ executable: URL, _ args: [String], stdin: Data?, onOutput: OutputHandler?) async throws -> ProcessResult
}

/// Runs a check's command (spec §17.1) as the leader of its own process group, in a fixed
/// folder with a fixed environment, never a shell. On a timeout, too much output or
/// cancellation the whole group gets SIGTERM, then SIGKILL after `killGrace`; when the
/// command exits, what it left in its group is killed. A check forced on a busy Studio
/// (`CheckPriority.isBackground`) runs at nice 10 in the Darwin background band from its first
/// instruction (`Spawn.process(_:background:)`), and so does everything it forks.
struct CheckProcessRunner: StreamingProcessRunning {
    let directory: URL
    let environment: [String: String]
    let timeout: Duration
    let outputLimit: Int
    var killGrace: Duration = .seconds(1)
    let groups: ProcessGroups
    /// Starts the leader, in the background when the check is forced (it is lowered before its
    /// first instruction, so nothing it forks runs at normal priority). Tests stand in a quit
    /// that comes while it starts.
    var spawn: @Sendable (TransportSpec, _ background: Bool) throws(TransportFailure) -> Spawn.Child = {
        spec, background throws(TransportFailure) in
        try Spawn.process(spec, background: background)
    }
    /// Collects the exited leader: its wait status, or nil when it cannot be collected.
    var reap: @Sendable (pid_t) -> Int32? = { Spawn.reap($0) }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        try await run(executable, args, stdin: stdin, onOutput: nil)
    }

    /// As `run(_:_:stdin:)`, with `onOutput` given each chunk as it is read (an update's live log).
    func run(_ executable: URL, _ args: [String], stdin: Data?, onOutput: OutputHandler?) async throws -> ProcessResult {
        guard !groups.isClosed else { throw CancellationError() }
        let child = try spawn(
            TransportSpec(executable: executable, arguments: args, environment: environment, workingDirectory: directory),
            CheckPriority.isBackground)
        // Closed while it started: it is killed at once, then collected as usual.
        if !groups.insert(child.pid) { killpg(child.pid, SIGKILL) }
        close(child.stdin)
        let control = GroupControl(pid: child.pid, killGrace: killGrace)
        let limits = (timeout: timeout, output: outputLimit)
        let (groups, reap) = (groups, reap)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Thread.detachNewThread {
                    continuation.resume(with: Result {
                        try Self.collect(child, control: control, limits: limits, groups: groups, reap: reap, onOutput: onOutput)
                    })
                }
            }
        } onCancel: {
            control.stop(.cancelled)
        }
    }

    /// Reads both pipes, waits for the leader, ends the group and collects the leader. A
    /// leader that cannot be collected reads as failed (status 255), never as a success.
    private static func collect(
        _ child: Spawn.Child, control: GroupControl, limits: (timeout: Duration, output: Int), groups: ProcessGroups,
        reap: (pid_t) -> Int32?, onOutput: OutputHandler?
    ) throws -> ProcessResult {
        let deadline = DispatchWorkItem { control.stop(.timedOut) }
        checkDeadlines.asyncAfter(deadline: .now() + limits.timeout.seconds, execute: deadline)
        let readers = DispatchGroup()
        let boxes = [OutputBox(), OutputBox()]
        for (descriptor, box, pipe) in zip3([child.stdout, child.stderr], boxes, [OutputPipe.stdout, .stderr]) {
            readers.enter()
            Thread.detachNewThread {
                defer { close(descriptor); readers.leave() }
                let forward = onOutput.map { handler in { @Sendable (data: Data) in handler(pipe, data) } }
                box.drain(descriptor, limit: limits.output, onChunk: forward) { control.stop(.outputTooLarge) }
            }
        }
        let exited = Spawn.awaitExit(child.pid)
        deadline.cancel()
        // The leader is gone but not collected: its group id is still ours to signal. When
        // the wait failed nothing is known about the id, so nothing is signalled.
        control.finish(killing: exited)
        _ = readers.wait(timeout: .now() + .seconds(2))
        groups.remove(child.pid)
        let status = reap(child.pid) ?? -1
        if let failure = control.failure { throw failure }
        return ProcessResult(status: exitStatus(status), stdout: boxes[0].value, stderr: boxes[1].value)
    }

    /// The exit code of a wait status; 128 plus the signal for a process a signal ended.
    static func exitStatus(_ status: Int32) -> Int32 {
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }
}

/// Signals one check's process group: the first reason to stop wins.
private final class GroupControl: Sendable {
    enum Reason { case cancelled, timedOut, outputTooLarge }

    private let pid: pid_t
    private let killGrace: Duration
    /// The reason, and whether the leader has exited (then only `finish` signals).
    private let state = Mutex<(reason: Reason?, exited: Bool)>((nil, false))

    init(pid: pid_t, killGrace: Duration) {
        self.pid = pid
        self.killGrace = killGrace
    }

    var failure: (any Error)? {
        switch state.withLock({ $0.reason }) {
        case .cancelled: CancellationError()
        case .timedOut: ProcessRunnerError.timedOut
        case .outputTooLarge: ProcessRunnerError.outputTooLarge
        case nil: nil
        }
    }

    /// Signals are sent under the lock, and `finish` marks the leader exited under it before
    /// the leader is collected: no signal can reach a later group that reused the id.
    func stop(_ reason: Reason) {
        state.withLock { current in
            if current.reason == nil { current.reason = reason }
            if !current.exited { killpg(pid, SIGTERM) }
        }
        checkDeadlines.asyncAfter(deadline: .now() + killGrace.seconds) { [self] in
            state.withLock { current in
                if !current.exited { killpg(pid, SIGKILL) }
            }
        }
    }

    /// The leader exited (`killing`): whatever it left in its group is killed now, once. From
    /// here on nothing is signalled.
    func finish(killing: Bool) {
        state.withLock { current in
            current.exited = true
            if killing { killpg(pid, SIGKILL) }
        }
    }
}

/// Where a check's time limit and kill grace fire. A queue of its own is served by a thread
/// of its own when Dispatch's shared pool is busy, so a held pool never delays a check's
/// clock. Its work is a signal or a flag, never a wait.
private let checkDeadlines = DispatchQueue(label: "octopod.check-runner.deadlines")

/// One pipe's bytes, up to a limit.
private final class OutputBox: Sendable {
    private let data = Mutex(Data())

    var value: Data { data.withLock { $0 } }

    func drain(_ descriptor: Int32, limit: Int, onChunk: (@Sendable (Data) -> Void)? = nil, onOverflow: () -> Void) {
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        var total = 0
        while total <= limit {
            let count = Spawn.retrying { read(descriptor, &buffer, buffer.count) }
            guard count > 0 else { return }
            total = data.withLock { stored in
                stored.append(contentsOf: buffer[..<count])
                return stored.count
            }
            onChunk?(Data(buffer[..<count]))
        }
        onOverflow()
    }
}

/// The elements of three sequences side by side.
private func zip3<A: Sequence, B: Sequence, C: Sequence>(_ a: A, _ b: B, _ c: C) -> [(A.Element, B.Element, C.Element)] {
    zip(zip(a, b), c).map { ($0.0, $0.1, $1) }
}

private extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

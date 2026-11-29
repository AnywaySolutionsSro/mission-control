import Darwin
import Foundation
import Synchronization

/// Whether the check running in this task was forced on a busy Studio: its process then runs
/// at background priority (`CheckProcessRunner`).
enum CheckPriority {
    @TaskLocal static var isBackground = false
}

/// The process groups of the checks running now, so that quitting can end them all.
final class ProcessGroups: Sendable {
    private let live = Mutex<Set<pid_t>>([])

    var count: Int { live.withLock { $0.count } }

    func insert(_ pid: pid_t) { live.withLock { _ = $0.insert(pid) } }

    func remove(_ pid: pid_t) { live.withLock { _ = $0.remove(pid) } }

    /// SIGKILL to every live group. A group's leader is not collected before it leaves this
    /// set, so its id cannot belong to another process yet.
    func killAll() {
        for pid in live.withLock({ $0 }) { killpg(pid, SIGKILL) }
    }
}

/// The fixed environment and folder a check runs in (spec §17.1): nothing is inherited from
/// the app. `HOMEBREW_NO_AUTO_UPDATE` keeps `brew outdated` from updating Homebrew first, so
/// its answer reflects Homebrew's last update.
enum CheckEnvironment {
    static let path = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    static let lang = "en_US.UTF-8"
    static let homebrew = ["HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ANALYTICS": "1", "HOMEBREW_NO_ENV_HINTS": "1"]

    static func fixed(home: String, user: String, temporary: String) -> [String: String] {
        ["HOME": home, "PATH": path, "LANG": lang, "USER": user, "TMPDIR": temporary].merging(homebrew) { first, _ in first }
    }

    /// Makes `folder` the checks' empty working folder: created with mode 0700 when missing,
    /// emptied, and refused unless it is a real folder (not a link) of this user.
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
        for entry in try files.contentsOfDirectory(atPath: path) {
            try files.removeItem(atPath: path + "/" + entry)
        }
    }
}

/// Runs a check's command (spec §17.1) as the leader of its own process group, in a fixed
/// folder with a fixed environment, never a shell. On a timeout, too much output or
/// cancellation the whole group gets SIGTERM, then SIGKILL after `killGrace`; when the
/// command exits, what it left in its group is killed. A check forced on a busy Studio
/// (`CheckPriority.isBackground`) runs at nice 10 in the Darwin background band.
struct CheckProcessRunner: ProcessRunning {
    let directory: URL
    let environment: [String: String]
    let timeout: Duration
    let outputLimit: Int
    var killGrace: Duration = .seconds(1)
    let groups: ProcessGroups

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        let child = try Spawn.process(TransportSpec(
            executable: executable, arguments: args, environment: environment, workingDirectory: directory))
        groups.insert(child.pid)
        if CheckPriority.isBackground {
            _ = setpriority(PRIO_PROCESS, id_t(child.pid), 10)
            _ = setpriority(PRIO_DARWIN_PROCESS, id_t(child.pid), PRIO_DARWIN_BG)
        }
        close(child.stdin)
        let control = GroupControl(pid: child.pid, killGrace: killGrace)
        let limits = (timeout: timeout, output: outputLimit)
        let groups = groups
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Thread.detachNewThread {
                    continuation.resume(with: Result {
                        defer { groups.remove(child.pid) }
                        return try Self.collect(child, control: control, limits: limits)
                    })
                }
            }
        } onCancel: {
            control.stop(.cancelled)
        }
    }

    /// Reads both pipes, waits for the leader, ends the group and collects the leader.
    private static func collect(
        _ child: (pid: Int32, stdin: Int32, stdout: Int32, stderr: Int32), control: GroupControl,
        limits: (timeout: Duration, output: Int)
    ) throws -> ProcessResult {
        let deadline = DispatchWorkItem { control.stop(.timedOut) }
        DispatchQueue.global().asyncAfter(deadline: .now() + limits.timeout.seconds, execute: deadline)
        let readers = DispatchGroup()
        let boxes = [OutputBox(), OutputBox()]
        for (descriptor, box) in zip([child.stdout, child.stderr], boxes) {
            readers.enter()
            Thread.detachNewThread {
                defer { close(descriptor); readers.leave() }
                box.drain(descriptor, limit: limits.output) { control.stop(.outputTooLarge) }
            }
        }
        _ = Spawn.awaitExit(child.pid)
        deadline.cancel()
        // The leader is gone but not collected: its group id is still ours to signal.
        control.finish()
        _ = readers.wait(timeout: .now() + .seconds(2))
        let status = Spawn.reap(child.pid) ?? -1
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
        DispatchQueue.global().asyncAfter(deadline: .now() + killGrace.seconds) { [self] in
            state.withLock { current in
                if !current.exited { killpg(pid, SIGKILL) }
            }
        }
    }

    /// The leader exited: whatever it left in its group is killed now, once.
    func finish() {
        state.withLock { current in
            current.exited = true
            killpg(pid, SIGKILL)
        }
    }
}

/// One pipe's bytes, up to a limit.
private final class OutputBox: Sendable {
    private let data = Mutex(Data())

    var value: Data { data.withLock { $0 } }

    func drain(_ descriptor: Int32, limit: Int, onOverflow: () -> Void) {
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            let count = Spawn.retrying { read(descriptor, &buffer, buffer.count) }
            guard count > 0 else { return }
            let total = data.withLock { stored in
                stored.append(contentsOf: buffer[..<count])
                return stored.count
            }
            if total > limit {
                onOverflow()
                return
            }
        }
    }
}

private extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

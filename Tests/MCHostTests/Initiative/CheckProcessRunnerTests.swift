import Darwin
import Foundation
import Testing
@testable import MCHost

/// The runner the initiative checks use. These tests start only `/usr/bin/env`, `/bin/sh`,
/// `/bin/pwd`, `sleep` and `ps`, never a package manager, in a temporary folder.
@Suite(.realProcesses, .serialized) struct CheckProcessRunnerTests {
    let folder: URL
    let groups = ProcessGroups()
    static let environment = CheckEnvironment.fixed(home: "/tmp/g5-home", user: "someone", temporary: "/tmp/g5-tmp/")

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("g5-check-\(UUID().uuidString)")
        try CheckEnvironment.prepare(folder)
    }

    func runner(timeout: Duration = .seconds(20), outputLimit: Int = 1 << 20) -> CheckProcessRunner {
        CheckProcessRunner(
            directory: folder, environment: Self.environment, timeout: timeout, outputLimit: outputLimit,
            killGrace: .milliseconds(200), groups: groups)
    }

    func sh(_ script: String, _ runner: CheckProcessRunner? = nil) async throws -> ProcessResult {
        try await (runner ?? self.runner()).run(URL(fileURLWithPath: "/bin/sh"), ["-c", script], stdin: nil)
    }

    func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    /// A process id written by the script to `name` in the folder.
    func pid(_ name: String) throws -> pid_t {
        try #require(pid_t(text(Data(contentsOf: folder.appendingPathComponent(name))).trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    /// The kernel's status of `pid` (`SRUN`, `SSTOP`, …); nil when there is no such process.
    static func processStatus(_ pid: pid_t) -> UInt32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info.pbi_status : nil
    }

    static func gone(_ pid: pid_t) async -> Bool {
        await eventually { kill(pid, 0) == -1 && errno == ESRCH }
    }

    @Test func aCheckGetsOnlyTheFixedEnvironmentAndItsOwnFolder() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        // The test runner's own variables are what must not reach the check. They are not
        // added to here: `setenv` races every other test's spawn (EFAULT, FLK8).
        let inherited = ProcessInfo.processInfo.environment.filter { Self.environment[$0.key] != $0.value }
        #expect(inherited.keys.contains("HOME"))
        let result = try await runner().run(URL(fileURLWithPath: "/usr/bin/env"), [], stdin: nil)
        #expect(result.status == 0)
        let lines = text(result.stdout).split(separator: "\n").map(String.init).sorted()
        #expect(lines == Self.environment.map { "\($0.key)=\($0.value)" }.sorted())
        #expect(lines.contains("HOMEBREW_NO_AUTO_UPDATE=1") && lines.contains("PATH=" + CheckEnvironment.path))
        #expect(Set(lines).isDisjoint(with: inherited.map { "\($0.key)=\($0.value)" }))
        let directory = try await runner().run(URL(fileURLWithPath: "/bin/pwd"), ["-P"], stdin: nil)
        let real = try #require(DiskScope.realPath(folder.path))
        #expect(text(directory.stdout) == real + "\n")
    }

    @Test func outputIsHandedOverAsItArrivesInOrder() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let chunks = SupervisorLogs.Box<[String]>([])
        let result = try await runner().run(
            URL(fileURLWithPath: "/bin/sh"), ["-c", "echo one; sleep 0.3; echo two >&2; sleep 0.3; echo three"], stdin: nil
        ) { pipe, data in
            chunks.withLock { $0.append("\(pipe == .stdout ? "out" : "err"):\(String(decoding: data, as: UTF8.self))") }
        }
        #expect(chunks.withLock { $0 } == ["out:one\n", "err:two\n", "out:three\n"])
        #expect(text(result.stdout) == "one\nthree\n" && text(result.stderr) == "two\n")
    }

    @Test func aTimeoutEndsTheWholeGroup() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        await #expect(throws: ProcessRunnerError.timedOut) {
            _ = try await sh("sleep 30 & echo $! > child; wait", runner(timeout: .seconds(1)))
        }
        #expect(await Self.gone(try pid("child")))
        #expect(groups.count == 0)
    }

    @Test func whatTheCommandLeftBehindIsKilledWhenItExits() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try await sh("sleep 30 & echo $! > child; exit 3")
        #expect(result.status == 3)
        #expect(await Self.gone(try pid("child")))
    }

    @Test func tooMuchOutputEndsTheRun() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        await #expect(throws: ProcessRunnerError.outputTooLarge) {
            _ = try await sh("while :; do echo yyyyyyyyyyyyyyyy; done", runner(outputLimit: 1_000))
        }
    }

    /// The nice value a check's `sh` reports for itself. The script waits for its stdin to
    /// close, which happens after the priority is set.
    func niceOfCheck() async throws -> String {
        text(try await sh("read x; ps -o nice= -p $$").stdout).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A child starts at this test process's own nice value. The gate may run niced (FLK10
    /// saw 5), so "normal" means "as the host", never a literal 0; a host niced past 10
    /// cannot lower a forced check back to 10.
    static var hostNice: Int32 { getpriority(PRIO_PROCESS, 0) }
    static var forcedNice: Int32 { max(10, hostNice) }
    /// The highest scheduling priority (`ps -o pri`) of the Darwin background band.
    static let backgroundBand = 4

    @Test func aForcedCheckRunsAtBackgroundPriority() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let forced = try await CheckPriority.$isBackground.withValue(true) { try await niceOfCheck() }
        #expect(forced == "\(Self.forcedNice)")
        #expect(try await niceOfCheck() == "\(Self.hostNice)")
    }

    /// The priority is set on the forced check's own leader only: checks that start at the
    /// same moment, forced or not, each keep their own.
    @Test func concurrentForcedAndNormalChecksKeepTheirOwnPriority() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let runs = 12
        let found = try await withThrowingTaskGroup(of: (forced: Bool, nice: String).self) { group in
            for run in 0..<runs {
                let forced = run.isMultiple(of: 2)
                group.addTask {
                    try await CheckPriority.$isBackground.withValue(forced) { (forced, try await niceOfCheck()) }
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(found.count == runs)
        for run in found {
            #expect(run.nice == "\(run.forced ? Self.forcedNice : Self.hostNice)")
        }
    }

    /// Blocks until the script has written `name` in the folder (it moves the file into
    /// place whole), or about 30 seconds have passed.
    func awaitFile(_ name: String) {
        let path = folder.appendingPathComponent(name).path
        for _ in 0..<3_000 where !FileManager.default.fileExists(atPath: path) { usleep(10_000) }
    }

    /// A leader that forks at once (FLK10): its child is in the background too, even when it
    /// forks before the runner gets the leader back. The stand-in spawn returns only after
    /// the child has reported its nice value.
    @Test func aForcedChecksChildrenAreBackgroundFromTheStart() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var late = runner()
        let wait = awaitFile
        late.spawn = { spec, background throws(TransportFailure) in
            let child = try Spawn.process(spec, background: background)
            wait("child-nice")
            return child
        }
        let script = "sh -c 'ps -o nice=,pri= -p $$' > n.tmp && mv n.tmp child-nice; read x; cat child-nice"
        let result = try await CheckPriority.$isBackground.withValue(true) { try await sh(script, late) }
        let fields = text(result.stdout).split(whereSeparator: \.isWhitespace).map(String.init)
        #expect(fields.first == "\(Self.forcedNice)")
        // The Darwin background band: its scheduling priority is 4 at most.
        #expect(fields.count == 2 && (Int(fields[1]) ?? .max) <= Self.backgroundBand, "\(fields)")
    }

    /// A background child whose priority cannot be lowered never runs: it is killed and
    /// collected while still suspended, and the start fails.
    @Test func aChildThatCannotBeLoweredIsKilledAndCollected() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let spec = TransportSpec(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "echo ran > ran"], environment: Self.environment,
            workingDirectory: folder)
        let seen = SupervisorLogs.Box<pid_t>(0)
        let status = SupervisorLogs.Box<UInt32?>(nil)
        #expect(throws: TransportFailure.spawnFailed(errno: EPERM)) {
            _ = try Spawn.process(spec, background: true) { pid in
                seen.withLock { $0 = pid }
                status.withLock { $0 = Self.processStatus(pid) }
                return EPERM
            }
        }
        // It was stopped before its first instruction when the lowering failed.
        #expect(status.withLock { $0 } == UInt32(SSTOP))
        let pid = seen.withLock { $0 }
        #expect(pid > 0)
        // Collected: no zombie is left with that id, and the script never ran.
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("ran").path))
        // The live step reports the failing call's error: no process has this id, so nothing
        // is lowered or signalled.
        #expect(Spawn.lowerPriority(Int32.max) == ESRCH)
    }

    @Test func quittingKillsTheChecksStillRunning() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let running = Task { try await sh("sleep 30") }
        #expect(await eventually { groups.count == 1 })
        groups.killAll()
        #expect(try await running.value.status == 128 + SIGKILL)
        #expect(groups.count == 0)
    }

    @Test func cancellingTheTaskEndsTheGroup() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let running = Task { try await sh("sleep 30 & echo $! > child; wait") }
        #expect(await eventually { (try? pid("child")) != nil })
        running.cancel()
        await #expect(throws: CancellationError.self) { _ = try await running.value }
        #expect(await Self.gone(try pid("child")))
    }

    @Test func aMissingExecutableOrAHostileArgumentIsRefusedUnrun() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        await #expect(throws: TransportFailure.notExecutable("/nonexistent/brew")) {
            _ = try await runner().run(URL(fileURLWithPath: "/nonexistent/brew"), [], stdin: nil)
        }
        await #expect(throws: TransportFailure.spawnFailed(errno: EINVAL)) {
            _ = try await runner().run(URL(fileURLWithPath: "/bin/sh"), ["-c", "true\0"], stdin: nil)
        }
        #expect(groups.count == 0)
    }

    @Test func exitStatusesAndSignalsMapToOneCode() {
        #expect(CheckProcessRunner.exitStatus(3 << 8) == 3)
        #expect(CheckProcessRunner.exitStatus(SIGKILL) == 128 + SIGKILL)
        #expect(CheckProcessRunner.exitStatus(0) == 0)
    }

    @Test func theFolderIsMadePrivateAndEmptyAndALinkIsRefused() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("left".utf8).write(to: folder.appendingPathComponent("leftover"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        chmod(folder.path, 0o755)
        try CheckEnvironment.prepare(folder)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [CheckEnvironment.marker])
        var info = stat()
        #expect(lstat(folder.path, &info) == 0 && info.st_mode & 0o777 == 0o700)
        let link = folder.deletingLastPathComponent().appendingPathComponent("g5-link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        defer { try? FileManager.default.removeItem(at: link) }
        #expect(throws: CocoaError.self) { try CheckEnvironment.prepare(link) }
        let file = folder.appendingPathComponent("file")
        try Data().write(to: file)
        #expect(throws: CocoaError.self) { try CheckEnvironment.prepare(file) }
    }

    @Test func aFolderWithoutTheMarkerIsNeverEmptied() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let other = folder.appendingPathComponent("someone-elses")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let kept = other.appendingPathComponent("keep.txt")
        try Data("mine".utf8).write(to: kept)
        #expect(throws: CocoaError.self) { try CheckEnvironment.prepare(other) }
        #expect(FileManager.default.fileExists(atPath: kept.path))
        // An empty folder is taken and marked.
        let empty = folder.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try CheckEnvironment.prepare(empty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: empty.path) == [CheckEnvironment.marker])
    }

    @Test func onlyTheProxySettingsComeFromTheHost() {
        let host = [
            "HTTPS_PROXY": "http://proxy.example.com:3128", "http_proxy": "http://proxy.example.com:3128", "NO_PROXY": "localhost",
            "all_proxy": "socks5://proxy.example.com:1080", "PYTHONPATH": "/x", "NODE_OPTIONS": "--x", "PIP_INDEX_URL": "http://x",
            "HTTP_PROXY": "bad\0value", "ALL_PROXY": String(repeating: "a", count: CheckEnvironment.maxProxyBytes + 1),
        ]
        let environment = CheckEnvironment.fixed(home: "/h", user: "u", temporary: "/t", host: host)
        #expect(Set(environment.keys).subtracting(Self.environment.keys) == ["HTTPS_PROXY", "http_proxy", "NO_PROXY", "all_proxy"])
        #expect(environment["HTTPS_PROXY"] == "http://proxy.example.com:3128")
    }

    @Test func afterQuittingNoCheckStarts() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        groups.killAll()
        #expect(groups.isClosed)
        await #expect(throws: CancellationError.self) { _ = try await sh("echo started > started") }
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("started").path))
        // One that was starting when the set closed is killed at once.
        let closed = ProcessGroups()
        closed.killAll()
        #expect(!closed.insert(12345))
        #expect(closed.count == 0)
    }

    /// A group that ignores SIGTERM gets SIGKILL once the grace has passed.
    @Test func aCheckIgnoringTermIsKilledAfterTheGrace() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        await #expect(throws: ProcessRunnerError.timedOut) {
            _ = try await sh("trap '' TERM; echo $$ > leader; sleep 30", runner(timeout: .seconds(1)))
        }
        #expect(await Self.gone(try pid("leader")))
        #expect(groups.count == 0)
    }

    /// Output longer than one read, but within the limit, is kept whole.
    @Test func outputOverSeveralReadsIsKeptWhole() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try await sh("head -c 200000 /dev/zero")
        #expect(result.status == 0)
        #expect(result.stdout == Data(count: 200_000))
    }

    /// Quitting while a check starts: its group is killed at once and collected.
    @Test func aCheckStartedWhileQuittingIsKilledAtOnce() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var quitting = runner()
        let groups = groups
        quitting.spawn = { spec, background throws(TransportFailure) in
            let child = try Spawn.process(spec, background: background)
            groups.killAll()
            return child
        }
        let result = try await quitting.run(URL(fileURLWithPath: "/bin/sh"), ["-c", "sleep 30"], stdin: nil)
        #expect(result.status == 128 + SIGKILL)
        #expect(groups.count == 0)
    }

    /// A leader that cannot be collected reads as failed, never as a success.
    @Test func aLeaderThatCannotBeCollectedReadsAsFailed() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var lost = runner()
        lost.reap = { pid in
            _ = Spawn.reap(pid)
            return nil
        }
        let result = try await lost.run(URL(fileURLWithPath: "/usr/bin/true"), [], stdin: nil)
        #expect(result.status == 255)
    }

    @Test func aGroupLeavesTheSetBeforeItsLeaderIsCollected() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try await sh("echo $$")
        let leader = try #require(pid_t(text(result.stdout).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(groups.count == 0)
        // Collected: no zombie is left with that id.
        #expect(kill(leader, 0) == -1 && errno == ESRCH)
    }
}

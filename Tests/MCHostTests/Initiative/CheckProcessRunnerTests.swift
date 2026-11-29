import Darwin
import Foundation
import Testing
@testable import MCHost

/// The runner the initiative checks use. These tests start only `/usr/bin/env`, `/bin/sh`,
/// `/bin/pwd`, `sleep` and `ps`, never a package manager, in a temporary folder.
@Suite(.serialized) struct CheckProcessRunnerTests {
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

    static func gone(_ pid: pid_t) async -> Bool {
        await eventually { kill(pid, 0) == -1 && errno == ESRCH }
    }

    @Test func aCheckGetsOnlyTheFixedEnvironmentAndItsOwnFolder() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let poison = ["PYTHONPATH": "/nonexistent-g5", "NODE_OPTIONS": "--g5", "NPM_CONFIG_G5_MARKER": "1", "PIP_G5_MARKER": "1"]
        for (name, value) in poison { setenv(name, value, 1) }
        defer { for name in poison.keys { unsetenv(name) } }
        let result = try await runner().run(URL(fileURLWithPath: "/usr/bin/env"), [], stdin: nil)
        #expect(result.status == 0)
        let lines = text(result.stdout).split(separator: "\n").map(String.init).sorted()
        #expect(lines == Self.environment.map { "\($0.key)=\($0.value)" }.sorted())
        #expect(lines.contains("HOMEBREW_NO_AUTO_UPDATE=1") && lines.contains("PATH=" + CheckEnvironment.path))
        #expect(!lines.contains { $0.hasPrefix("PYTHONPATH") || $0.hasPrefix("NODE_OPTIONS") || $0.hasPrefix("NPM_CONFIG_") || $0.hasPrefix("PIP_") })
        let directory = try await runner().run(URL(fileURLWithPath: "/bin/pwd"), ["-P"], stdin: nil)
        let real = try #require(DiskScope.realPath(folder.path))
        #expect(text(directory.stdout) == real + "\n")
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

    @Test func aForcedCheckRunsAtBackgroundPriority() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        // The script waits for its stdin to close, which happens after the priority is set.
        let script = "read x; ps -o nice= -p $$"
        let forced = try await CheckPriority.$isBackground.withValue(true) { try await sh(script) }
        #expect(text(forced.stdout).trimmingCharacters(in: .whitespacesAndNewlines) == "10")
        let normal = try await sh(script)
        #expect(text(normal.stdout).trimmingCharacters(in: .whitespacesAndNewlines) == "0")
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
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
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
}

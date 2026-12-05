import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A hook process runner that runs nothing: it records each call, what the call's folder
/// held when it came, and answers with `output`.
final class FakeHookProcesses: HookProcessRunning {
    struct Seen: Sendable {
        let call: HookProcessCall
        let timeout: Duration
        let maxOutputBytes: Int
        /// The names in the call's folder when the call came; nil when it was no folder.
        let folder: [String]?
    }

    private let state: Mutex<(seen: [Seen], output: HookProcessOutput)>

    init(_ output: HookProcessOutput = HookProcessOutput(status: 0, timedOut: false, stdout: Data(), stderr: Data())) {
        state = Mutex(([], output))
    }

    var seen: [Seen] { state.withLock { $0.seen } }
    var calls: [HookProcessCall] { seen.map(\.call) }

    func answer(_ output: HookProcessOutput) {
        state.withLock { $0.output = output }
    }

    func run(_ call: HookProcessCall, timeout: Duration, maxOutputBytes: Int) async -> HookProcessOutput {
        let folder = try? FileManager.default.contentsOfDirectory(atPath: call.cwd.path)
        return state.withLock { current in
            current.seen.append(Seen(call: call, timeout: timeout, maxOutputBytes: maxOutputBytes, folder: folder))
            return current.output
        }
    }
}

/// A folder of its own for one test, under the real temporary folder.
struct HookTestFolder {
    let base: URL

    init() throws {
        base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("octopod-hooktest-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    /// A runner over `processes` that makes its folders here.
    func runner(_ processes: any HookProcessRunning, environment: [String: String] = Self.environment) -> HookTestRunner {
        let base = base
        return HookTestRunner(runner: processes, makeDirectory: { try HookTestRunner.newFolder(in: base) }, environment: environment)
    }

    /// What the host's agents get, with the keys a hook must never see.
    static let environment = [
        "HOME": "/Users/someone", "PATH": "/usr/bin:/bin", "ANTHROPIC_API_KEY": "sk-ant-never", "OPENAI_API_KEY": "sk-never",
        "CLAUDE_CODE_ENTRYPOINT": "cli", "MC_SESSION_ID": "s",
    ]

    func cleanup() {
        try? FileManager.default.removeItem(at: base)
    }
}

/// The hook test runner with a fake process runner: what it hands the process and what it
/// makes of the output.
@Suite(.timeLimit(.minutes(1))) struct HookTestRunnerTests {
    static let command = "node ~/.codex/hooks/a.js"
    static let sample = HookReplyShape.defaultSample(agent: .codex, event: "PostToolUse")

    @Test func itRunsInAnEmptyFolderWithTheSampleOnStdinAndAScrubbedEnvironment() async throws {
        let folder = try HookTestFolder()
        defer { folder.cleanup() }
        let processes = FakeHookProcesses()
        _ = await folder.runner(processes).run(command: Self.command, sample: Self.sample, agent: .codex, event: "PostToolUse")
        let seen = try #require(processes.seen.first)
        let call = seen.call
        #expect(call.executable.path == "/bin/sh")
        #expect(call.args == ["-c", Self.command])
        // The sample as the card showed it, with its cwd set to the run folder.
        guard case .object(var expected) = try JSONDecoder().decode(JSONValue.self, from: Data(Self.sample.utf8)) else {
            Issue.record("the sample is an object")
            return
        }
        expected["cwd"] = .string(call.cwd.path)
        #expect(try JSONDecoder().decode(JSONValue.self, from: call.stdin) == .object(expected))
        #expect(call.environment == ["HOME": "/Users/someone", "PATH": "/usr/bin:/bin"])
        #expect(call.environment["ANTHROPIC_API_KEY"] == nil)
        #expect(seen.folder == [])
        #expect(call.cwd.deletingLastPathComponent().path == folder.base.path)
        #expect(!FileManager.default.fileExists(atPath: call.cwd.path))
        #expect(seen.timeout == .seconds(10) && seen.maxOutputBytes == 64 << 10)
        // A folder written without its closing slash is taken as it is.
        #expect(HookTestRunner.stdin("{}", in: URL(fileURLWithPath: "/tmp/run", isDirectory: false)) == Data(#"{"cwd":"/tmp/run"}"#.utf8))
    }

    @Test func aHookThatNeverEndsIsKilledAtTenSeconds() async throws {
        let folder = try HookTestFolder()
        defer { folder.cleanup() }
        let processes = FakeHookProcesses(HookProcessOutput(status: nil, timedOut: true, stdout: Data("partial".utf8), stderr: Data()))
        let result = await folder.runner(processes).run(command: "sleep 99", sample: "{}", agent: .claude, event: "Stop")
        #expect(result.timedOut)
        #expect(result.status == nil)
        #expect(result.stdout == "partial")
        #expect(result.verdict == HookReplyShape.notFinished)
        #expect(processes.seen.first?.timeout == HookTestRunner.timeout)
        #expect(HookTestRunner.timeout == .seconds(10))
    }

    @Test func outputIsCutRedactedAndSanitized() async throws {
        let folder = try HookTestFolder()
        defer { folder.cleanup() }
        let secret = "API_TOKEN=FAKEHOOKOUTPUT sk-ant-FAKE0123456789abcdefghijklmnop"
        let noisy = "\u{1B}[31mred\u{1B}[0m \u{202E}evil\u{200B}\n" + secret + "\n" + String(repeating: "x", count: 80 << 10)
        let processes = FakeHookProcesses(HookProcessOutput(
            status: 0, timedOut: false, stdout: Data(noisy.utf8), stderr: Data(("Bearer FAKEBEARER\n" + noisy).utf8)))
        let result = await folder.runner(processes).run(command: "x", sample: "{}", agent: .codex, event: "Stop")
        for text in [result.stdout, result.stderr] {
            #expect(text.utf8.count <= HookTestRunner.shownBytes)
            expectNoSecret(text)
            #expect(!text.unicodeScalars.contains { $0 == "\u{1B}" || $0 == "\u{202E}" || $0 == "\u{200B}" })
            #expect(text.hasSuffix(SupervisorText.ellipsis))
        }
        #expect(result.stdout.hasPrefix("[31mred[0m evil\n"))
        #expect(result.verdict == "Codex expects one JSON reply object; this output is not one.")
    }

    @Test func theVerdictIsOnTheWholeKeptOutputAndTheTimeIsRounded() async throws {
        let folder = try HookTestFolder()
        defer { folder.cleanup() }
        let processes = FakeHookProcesses(HookProcessOutput(status: 0, timedOut: false, stdout: Data(Self.sample.utf8), stderr: Data()))
        let result = await folder.runner(processes).run(command: "cat", sample: Self.sample, agent: .codex, event: "PostToolUse")
        #expect(result.status == 0 && !result.timedOut)
        #expect(result.verdict == "Codex expects one JSON reply object; this printed its input back.")
        #expect(result.seconds >= 0 && result.seconds < 5)
        #expect(HookTestRunner.seconds(.milliseconds(1_234)) == 1.23)
        #expect(HookTestRunner.seconds(.seconds(10)) == 10)
    }

    @Test func aSampleThatIsNotAnObjectNeverRuns() async throws {
        let folder = try HookTestFolder()
        defer { folder.cleanup() }
        let processes = FakeHookProcesses()
        for sample in ["{", "[1]", ""] {
            let result = await folder.runner(processes).run(command: "x", sample: sample, agent: .codex, event: "Stop")
            #expect(result.verdict == HookTestRunner.badSample && result.status == nil)
        }
        #expect(processes.calls.isEmpty)
        #expect((try FileManager.default.contentsOfDirectory(atPath: folder.base.path)).isEmpty)
    }

    @Test func aHookThatDidNotStartSaysSo() async throws {
        let folder = try HookTestFolder()
        defer { folder.cleanup() }
        let processes = FakeHookProcesses(HookProcessOutput(status: nil, timedOut: false, stdout: Data(), stderr: Data()))
        let result = await folder.runner(processes).run(command: "x", sample: "{}", agent: .codex, event: "Stop")
        #expect(result.status == nil && !result.timedOut)
        #expect(result.verdict == HookReplyShape.notStarted)
    }

    /// No folder, a folder that already holds something, or a link: nothing runs.
    @Test func withoutANewEmptyFolderNothingRuns() async throws {
        let folder = try HookTestFolder()
        defer { folder.cleanup() }
        let processes = FakeHookProcesses()
        let full = folder.base.appendingPathComponent("full")
        try FileManager.default.createDirectory(at: full, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: full.appendingPathComponent("planted"))
        let link = folder.base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder.base.appendingPathComponent("empty"))
        try FileManager.default.createDirectory(at: folder.base.appendingPathComponent("empty"), withIntermediateDirectories: true)
        let makers: [@Sendable () throws -> URL] = [
            { throw CocoaError(.fileWriteNoPermission) }, { full }, { link },
            { folder.base.appendingPathComponent("missing") },
        ]
        for make in makers {
            let runner = HookTestRunner(runner: processes, makeDirectory: make, environment: [:])
            let result = await runner.run(command: "x", sample: "{}", agent: .codex, event: "Stop")
            #expect(result == HookTestRunner.Result(
                status: nil, timedOut: false, seconds: 0, stdout: "", stderr: "", verdict: HookTestRunner.noFolder))
        }
        #expect(processes.calls.isEmpty)
        // The planted file was not removed: the runner removes only its own empty folder.
        #expect(FileManager.default.fileExists(atPath: full.appendingPathComponent("planted").path))
    }

    @Test func aNewFolderIsPrivateAndNeverReused() throws {
        let folder = try HookTestFolder()
        defer { folder.cleanup() }
        let one = try HookTestRunner.newFolder(in: folder.base)
        let two = try HookTestRunner.newFolder(in: folder.base)
        #expect(one != two)
        #expect(HookTestRunner.isEmptyFolder(one))
        let mode = try #require(try FileManager.default.attributesOfItem(atPath: one.path)[.posixPermissions] as? Int)
        #expect(mode == 0o700)
        // A missing parent is made, private; a parent that is a file is refused.
        let nested = try HookTestRunner.newFolder(in: folder.base.appendingPathComponent("made/here"))
        #expect(HookTestRunner.isEmptyFolder(nested))
        let parentMode = try #require(try FileManager.default.attributesOfItem(atPath: folder.base.appendingPathComponent("made/here").path)[.posixPermissions] as? Int)
        #expect(parentMode == 0o700)
        let file = folder.base.appendingPathComponent("file")
        try Data().write(to: file)
        #expect(throws: (any Error).self) { try HookTestRunner.newFolder(in: file) }
    }
}

/// The real hook process runner, on `/bin/sh` scripts in a temporary folder. Nothing here
/// runs a hook of the user's.
@Suite(.realProcesses, .timeLimit(.minutes(1))) struct SpawnedHookProcessTests {
    static let environment = ["PATH": "/usr/bin:/bin", "MARK": "only-this"]

    func call(_ script: String, in folder: URL, stdin: String = "", executable: String = "/bin/sh") -> HookProcessCall {
        HookProcessCall(
            executable: URL(fileURLWithPath: executable), args: ["-c", script], stdin: Data(stdin.utf8),
            environment: Self.environment, cwd: folder)
    }

    @Test func itReadsTheSampleRunsInTheFolderWithOnlyTheGivenEnvironment() async throws {
        let folder = try HookTestFolder()
        defer { folder.cleanup() }
        let output = await SpawnedHookProcess().run(
            call("cat; echo; pwd; env | sort; echo oops >&2; exit 3", in: folder.base, stdin: #"{"a":1}"#),
            timeout: .seconds(20), maxOutputBytes: 64 << 10)
        let lines = String(decoding: output.stdout, as: UTF8.self).split(separator: "\n").map(String.init)
        #expect(lines.first == #"{"a":1}"#)
        #expect(lines[1] == folder.base.path)
        #expect(lines.contains("MARK=only-this") && !lines.contains { $0.hasPrefix("HOME=") || $0.hasPrefix("ANTHROPIC") })
        #expect(String(decoding: output.stderr, as: UTF8.self) == "oops\n")
        #expect(output.status == 3 && !output.timedOut)
    }

    @Test func aHookThatNeverEndsIsKilledWithItsGroup() async throws {
        let folder = try HookTestFolder()
        defer { folder.cleanup() }
        let started = ContinuousClock.now
        let output = await SpawnedHookProcess().run(
            call("sleep 3600 & echo $! > child; echo started; wait", in: folder.base), timeout: .milliseconds(500),
            maxOutputBytes: 1024)
        #expect(ContinuousClock.now - started < .seconds(120))
        #expect(output.timedOut && output.status == nil)
        #expect(String(decoding: output.stdout, as: UTF8.self) == "started\n")
        let child = try #require(Int32(try String(contentsOf: folder.base.appendingPathComponent("child"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(await eventually { kill(child, 0) != 0 })
    }

    @Test func whatAHookLeavesBehindIsKilledWhenItExits() async throws {
        let folder = try HookTestFolder()
        defer { folder.cleanup() }
        let output = await SpawnedHookProcess().run(
            call("sleep 30 > /dev/null 2>&1 & echo $! > child", in: folder.base), timeout: .seconds(20), maxOutputBytes: 1024)
        #expect(output.status == 0 && !output.timedOut)
        let child = try #require(Int32(try String(contentsOf: folder.base.appendingPathComponent("child"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(await eventually { kill(child, 0) != 0 })
    }

    @Test func outputPastTheLimitIsDroppedNotWaitedOn() async throws {
        let folder = try HookTestFolder()
        defer { folder.cleanup() }
        let output = await SpawnedHookProcess().run(
            call("head -c 300000 /dev/zero; head -c 5000 /dev/zero >&2", in: folder.base), timeout: .seconds(20), maxOutputBytes: 1000)
        #expect(output.stdout.count == 1000 && output.stderr.count == 1000)
        #expect(output.status == 0)
    }

    @Test func aShellThatCannotStartRunsNothing() async throws {
        let folder = try HookTestFolder()
        defer { folder.cleanup() }
        let output = await SpawnedHookProcess().run(
            call("true", in: folder.base, executable: folder.base.appendingPathComponent("no-shell").path),
            timeout: .seconds(5), maxOutputBytes: 1000)
        #expect(output == HookProcessOutput(status: nil, timedOut: false, stdout: Data(), stderr: Data()))
    }

    /// A descendant that leaves the group and keeps the pipe open is not waited for: its
    /// reader stops after the grace period and closes the pipe.
    @Test func aPipeHeldOutsideTheGroupIsClosedAfterTheGrace() async throws {
        let folder = try HookTestFolder()
        defer { folder.cleanup() }
        let script = "/usr/bin/perl -e 'use POSIX qw(setsid); exit 0 if fork; setsid(); open(my $f, \">\", \"child\"); print $f $$; close $f; sleep 3600' & sleep 0.3; echo done"
        let started = ContinuousClock.now
        let output = await SpawnedHookProcess().run(call(script, in: folder.base), timeout: .seconds(15), maxOutputBytes: 1024)
        let elapsed = ContinuousClock.now - started
        #expect(output.status == 0 && String(decoding: output.stdout, as: UTF8.self) == "done\n")
        #expect(elapsed < .seconds(120))
        let child = Int32(try String(contentsOf: folder.base.appendingPathComponent("child"), encoding: .utf8)) ?? 0
        #expect(child > 0)
        if child > 0 { kill(child, SIGKILL) }
    }

    /// A sample larger than the pipe takes at once is cut, never waited on.
    @Test func aSampleTheHookDoesNotReadNeverBlocks() async throws {
        let folder = try HookTestFolder()
        defer { folder.cleanup() }
        let output = await SpawnedHookProcess().run(
            call("exit 0", in: folder.base, stdin: String(repeating: "x", count: 1 << 20)), timeout: .seconds(20), maxOutputBytes: 1000)
        #expect(output.status == 0)
    }
}

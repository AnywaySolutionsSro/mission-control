import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A runner for updates: the re-check's command gets `check`, any other command `update`
/// (after `gate` opens, when there is one). It records every call; nothing is run.
final class UpdateScriptRunner: ProcessRunning, Sendable {
    static let checkArguments = [BrewCheck.arguments, NpmCheck.arguments, PnpmCheck.arguments, PipCheck.arguments]

    private let check: CheckRunner.Reply
    private let update: CheckRunner.Reply
    private let gate: CheckGate?
    private let recorded = Mutex<[CheckRunner.Call]>([])

    init(check: CheckRunner.Reply, update: CheckRunner.Reply = .output(status: 0, stdout: Data("ok\n".utf8)), gate: CheckGate? = nil) {
        self.check = check
        self.update = update
        self.gate = gate
    }

    convenience init(fixture: String, status: Int32 = 0, update: CheckRunner.Reply = .output(status: 0, stdout: Data("ok\n".utf8))) {
        self.init(check: .output(status: status, stdout: InitiativeFixtures.data(fixture)), update: update)
    }

    var calls: [CheckRunner.Call] { recorded.withLock { $0 } }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        recorded.withLock { $0.append(CheckRunner.Call(executable: executable.path, args: args)) }
        let isCheck = Self.checkArguments.contains(args)
        if !isCheck { await gate?.wait() }
        switch isCheck ? check : update {
        case .output(let status, let stdout): return ProcessResult(status: status, stdout: stdout, stderr: Data())
        case .error(let error): throw error
        }
    }
}

/// Collects what `onLog` was given.
final class LogCollector: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    var onLog: @Sendable (String) -> Void { { line in self.lines.withLock { $0.append(line) } } }
}

/// Acting on a suggested update (spec §17.4, ruling R38): re-checked at the click, one fixed
/// command from the host's own table, one at a time, a bounded clean log.
@Suite(.timeLimit(.minutes(1))) struct UpdateRunnerTests {
    static let brew = "/opt/homebrew/bin/brew"

    static func updates(_ runner: any ProcessRunning) -> UpdateRunner {
        UpdateRunner(runner: runner, checkRunner: runner, tools: InitiativeFixtures.homebrew)
    }

    /// The item a check of `fixture` reports about `subject`, as the store would give it back.
    static func item(_ check: any InitiativeCheck, fixture: String, status: Int32 = 0, subject: String) async throws -> Suggestion {
        let result = await check.run(CheckRunner(status: status, stdout: InitiativeFixtures.data(fixture)), tools: InitiativeFixtures.homebrew)
        guard case .facts(let facts, _) = result else { throw CancellationError() }
        let fact = try #require(facts.first { $0.subject == subject })
        return suggestion(fact)
    }

    static func suggestion(_ fact: SuggestionFact, facts: String? = nil, action: Suggestion.Action? = nil) -> Suggestion {
        Suggestion(
            id: fact.id, kind: fact.kind, subject: fact.subject, projectPath: nil, title: fact.title, detail: fact.detail,
            urgency: fact.urgency, facts: facts ?? fact.facts, action: action ?? fact.action, firstSeen: Date(timeIntervalSince1970: 0))
    }

    static func item(kind: Suggestion.Kind, subject: String = "ripgrep", facts: String = "1->2", action: Suggestion.Action = .none) -> Suggestion {
        suggestion(SuggestionFact(
            kind: kind, subject: subject, projectPath: nil, title: "t", detail: "d", urgency: .info, facts: facts, action: action))
    }

    @Test func anUpdateIsRecheckedAndRunsExactlyItsOneCommand() async throws {
        let runner = UpdateScriptRunner(fixture: "brew-outdated", update: .output(status: 0, stdout: Data("==> Upgrading ripgrep\n".utf8)))
        let log = LogCollector()
        let ripgrep = try await Self.item(BrewCheck(), fixture: "brew-outdated", subject: "ripgrep")
        let state = await Self.updates(runner).run(ripgrep, recheck: BrewCheck(), onLog: log.onLog)
        #expect(runner.calls.map(\.args) == [["outdated", "--json=v2"], ["upgrade", "--formula", "ripgrep"]])
        #expect(runner.calls.map(\.executable) == [Self.brew, Self.brew])
        #expect(state == .succeeded)
        #expect(log.all.first == "$ brew upgrade --formula ripgrep")
        #expect(log.all.last == "$ brew upgrade --formula ripgrep\n==> Upgrading ripgrep")
    }

    @Test func eachManagerRunsItsOwnPinnedCommand() async throws {
        let cases: [(any InitiativeCheck, String, String, Int32, [String])] = [
            (NpmCheck(), "npm-outdated", "node-gyp", 1, ["install", "-g", "node-gyp@11.0.0"]),
            (PnpmCheck(), "pnpm-outdated", "typescript", 1, ["add", "-g", "typescript@5.6.2"]),
            (PipCheck(), "pip-outdated", "requests", 0, ["-E", "-m", "pip", "install", "--user", "--upgrade", "requests==2.32.3"]),
            (BrewCheck(), "brew-outdated", "hashicorp/tap/terraform", 0, ["upgrade", "--formula", "hashicorp/tap/terraform"]),
        ]
        for (check, fixture, subject, status, command) in cases {
            let runner = UpdateScriptRunner(fixture: fixture, status: status)
            let item = try await Self.item(check, fixture: fixture, status: status, subject: subject)
            #expect(await Self.updates(runner).run(item, recheck: check, onLog: { _ in }) == .succeeded)
            #expect(runner.calls.last?.args == command)
        }
    }

    @Test func ifTheVersionsChangedNothingRuns() async throws {
        let runner = UpdateScriptRunner(fixture: "brew-outdated")
        let ripgrep = try await Self.item(BrewCheck(), fixture: "brew-outdated", subject: "ripgrep")
        let stale = Suggestion(
            id: ripgrep.id, kind: ripgrep.kind, subject: ripgrep.subject, projectPath: nil, title: ripgrep.title,
            detail: ripgrep.detail, urgency: .info, facts: "14.0.0->14.1.1", action: ripgrep.action, firstSeen: ripgrep.firstSeen)
        let state = await Self.updates(runner).run(stale, recheck: BrewCheck(), onLog: { _ in })
        #expect(state == .refused("the versions changed; the list was refreshed"))
        #expect(runner.calls.count == 1)
        // Updated (or removed) since: the re-check no longer reports it.
        let gone = UpdateScriptRunner(check: .output(status: 0, stdout: Data(#"{"formulae":[],"casks":[]}"#.utf8)))
        #expect(await Self.updates(gone).run(ripgrep, recheck: BrewCheck(), onLog: { _ in }) == .refused(UpdateRunner.Refusal.changed))
        #expect(gone.calls.count == 1)
    }

    @Test func aCaskAMacOSUpdateOrAnUnknownIdCannotBeRun() async throws {
        let runner = UpdateScriptRunner(fixture: "brew-outdated")
        let updates = Self.updates(runner)
        let cask = Self.item(kind: .brewCask, subject: "docker", action: .copyCommand(["brew", "upgrade", "--cask", "docker"]))
        #expect(await updates.run(cask, recheck: BrewCheck(), onLog: { _ in }) == .refused("a cask is updated by hand: copy its command"))
        let macOS = Self.item(kind: .macOSUpdate, subject: "macOS 26.2", action: .openSoftwareUpdate)
        #expect(await updates.run(macOS, recheck: BrewCheck(), onLog: { _ in }) == .refused("macOS updates are installed from Software Update"))
        for kind in [Suggestion.Kind.environment, .agentUpdate, .idea, .unknown, .diskPressure] {
            #expect(await updates.run(Self.item(kind: kind), recheck: BrewCheck(), onLog: { _ in }) == .refused(UpdateRunner.Refusal.notRunnable))
        }
        // An id that is not its kind and subject, or a check that does not cover the kind.
        let ripgrep = try await Self.item(BrewCheck(), fixture: "brew-outdated", subject: "ripgrep")
        let renamed = Suggestion(
            id: "brewFormula:jq", kind: .brewFormula, subject: "ripgrep", projectPath: nil, title: "", detail: "", urgency: .info,
            facts: ripgrep.facts, action: ripgrep.action, firstSeen: ripgrep.firstSeen)
        #expect(await updates.run(renamed, recheck: BrewCheck(), onLog: { _ in }) == .refused(UpdateRunner.Refusal.notRunnable))
        #expect(await updates.run(ripgrep, recheck: NpmCheck(), onLog: { _ in }) == .refused(UpdateRunner.Refusal.notRunnable))
        #expect(runner.calls.isEmpty)
    }

    @Test func aRecheckThatCannotRunRefuses() async throws {
        let ripgrep = try await Self.item(BrewCheck(), fixture: "brew-outdated", subject: "ripgrep")
        let missing = UpdateRunner(runner: CheckRunner(""), checkRunner: CheckRunner(""), tools: InitiativeFixtures.none)
        #expect(await missing.run(ripgrep, recheck: BrewCheck(), onLog: { _ in }) == .refused(UpdateRunner.Refusal.notInstalled))
        let failing = UpdateScriptRunner(check: .output(status: 1, stdout: Data()))
        #expect(await Self.updates(failing).run(ripgrep, recheck: BrewCheck(), onLog: { _ in })
            == .refused("the versions could not be checked again: brew exited with status 1"))
        #expect(failing.calls.count == 1)
    }

    @Test func onlyOneUpdateRunsAtATime() async throws {
        let gate = CheckGate()
        let runner = UpdateScriptRunner(check: .output(status: 0, stdout: InitiativeFixtures.data("brew-outdated")), gate: gate)
        let updates = Self.updates(runner)
        let ripgrep = try await Self.item(BrewCheck(), fixture: "brew-outdated", subject: "ripgrep")
        let first = Task { await updates.run(ripgrep, recheck: BrewCheck(), onLog: { _ in }) }
        while runner.calls.count < 2 { await Task.yield() }
        #expect(updates.gate.isRunning)
        let second = await updates.run(ripgrep, recheck: BrewCheck(), onLog: { _ in })
        #expect(second == .refused("another update is running"))
        #expect(runner.calls.count == 2)
        gate.release()
        #expect(await first.value == .succeeded)
        #expect(!updates.gate.isRunning)
        #expect(await updates.run(ripgrep, recheck: BrewCheck(), onLog: { _ in }) == .succeeded)
    }

    @Test func theLogIsSanitizedAndKeepsItsLast64KiB() async throws {
        var output = (0..<2_000).map { "line \($0) " + String(repeating: "x", count: 60) }.joined(separator: "\n")
        output += "\n\u{1B}[31mred\u{1B}[0m and \u{202E}reversed\r\nprogress 10%\rprogress 100%\n\n"
        let runner = UpdateScriptRunner(fixture: "brew-outdated", update: .output(status: 1, stdout: Data(output.utf8)))
        let log = LogCollector()
        let ripgrep = try await Self.item(BrewCheck(), fixture: "brew-outdated", subject: "ripgrep")
        #expect(await Self.updates(runner).run(ripgrep, recheck: BrewCheck(), onLog: log.onLog) == .failed(status: 1))
        let tail = try #require(log.all.last)
        #expect(tail.utf8.count <= UpdateRunner.maxLogBytes)
        #expect(tail.utf8.count > UpdateRunner.maxLogBytes - 100)
        #expect(tail.hasSuffix("red and reversed\nprogress 10%\nprogress 100%"))
        #expect(!tail.contains("\u{1B}") && !tail.contains("\u{202E}") && !tail.contains("\r"))
        // The oldest lines, the command among them, are the ones left out.
        #expect(!tail.contains("$ brew") && !tail.hasPrefix("line 0 "))
        #expect(LiveLog.tail(["a", "b"]) == "a\nb")
        #expect(LiveLog.clean(String(repeating: "y", count: 5_000)) == String(repeating: "y", count: 1_999) + "…")
    }

    @Test func theLogIsLiveMergedInOrderAndHidesTokens() async throws {
        let ripgrep = try await Self.item(BrewCheck(), fixture: "brew-outdated", subject: "ripgrep")
        let chunks: [(OutputPipe, String)] = [
            (.stdout, "==> Down"), (.stdout, "loading\n"), (.stderr, "Warning: token npm_abcdefghijklmnopqrstuvwxyz1234\n"),
            (.stdout, "==> Pouring\r50%\r100%"), (.stderr, "half a line"),
        ]
        let runner = StreamingUpdateRunner(fixture: "brew-outdated", chunks: chunks)
        let log = LogCollector()
        var updates = Self.updates(runner)
        updates.logInterval = .zero
        #expect(await updates.run(ripgrep, recheck: BrewCheck(), onLog: log.onLog) == .succeeded)
        let command = "$ brew upgrade --formula ripgrep"
        #expect(log.all.first == command)
        // Each chunk sends the tail; a line counts once it ends (or the command does).
        #expect(log.all.contains(command + "\n==> Downloading"))
        #expect(log.all.last == [command, "==> Downloading", "Warning: token ‹redacted›", "==> Pouring", "50%", "100%", "half a line"]
            .joined(separator: "\n"))
        #expect(!log.all.joined().contains("npm_abcdef"))
        // With the app's interval, chunks that come together send one tail, then the last.
        let slow = StreamingUpdateRunner(fixture: "brew-outdated", chunks: chunks)
        let throttled = LogCollector()
        #expect(await Self.updates(slow).run(ripgrep, recheck: BrewCheck(), onLog: throttled.onLog) == .succeeded)
        #expect(throttled.all.count == 3)
        #expect(throttled.all.last == log.all.last)
    }

    @Test func aTokenAcrossAForcedFlushIsStillHidden() {
        let token = "npm_" + String(repeating: "a", count: 40)
        // The token straddles the 8 KiB point where an endless line is flushed.
        let head = String(repeating: "x", count: LiveLog.maxPartialBytes - 20)
        let log = LiveLog(command: "$ npm", interval: .zero, onLog: { _ in })
        log.append(Data((head + token + String(repeating: "y", count: 300)).utf8), from: .stdout)
        log.finish()
        #expect(!log.tail.contains("npm_aaaa"))
        // The last 256 bytes were carried into the next line, which the end then flushed.
        #expect(log.tail.split(separator: "\n").last == Substring(String(repeating: "y", count: 256)))
        // A token past the cut of a long line is hidden before the line is cut.
        #expect(!LiveLog.clean(String(repeating: "z", count: 1_990) + " " + token).contains("npm_"))
    }

    @Test func theFolderIsEmptiedBeforeEachUpdate() async throws {
        let ripgrep = try await Self.item(BrewCheck(), fixture: "brew-outdated", subject: "ripgrep")
        let emptied = SupervisorLogs.Box(0)
        var updates = Self.updates(UpdateScriptRunner(fixture: "brew-outdated"))
        updates.prepareFolder = { emptied.withLock { $0 += 1 } }
        #expect(await updates.run(ripgrep, recheck: BrewCheck(), onLog: { _ in }) == .succeeded)
        #expect(emptied.withLock { $0 } == 1)
        let runner = UpdateScriptRunner(fixture: "brew-outdated")
        var refusing = Self.updates(runner)
        refusing.prepareFolder = { throw CocoaError(.fileWriteNoPermission) }
        #expect(await refusing.run(ripgrep, recheck: BrewCheck(), onLog: { _ in }) == .refused("the updates' folder cannot be used"))
        #expect(runner.calls.map(\.args) == [BrewCheck.arguments])
        // The app's updates empty the checks' folder (marker kept).
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("g6-update-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try CheckEnvironment.prepare(folder)
        try Data("x".utf8).write(to: folder.appendingPathComponent("setup.py"))
        let checks = CheckProcessRunner(
            directory: folder, environment: [:], timeout: .seconds(60), outputLimit: 1, groups: ProcessGroups())
        try UpdateRunner.standard(checks: checks, tools: InitiativeFixtures.homebrew).prepareFolder()
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [CheckEnvironment.marker])
    }

    @Test func aTimeoutKillsTheGroupAndFails() async throws {
        let ripgrep = try await Self.item(BrewCheck(), fixture: "brew-outdated", subject: "ripgrep")
        let endings: [(any Error, UpdateState, String)] = [
            (ProcessRunnerError.timedOut, .failed(status: 124), "The update took longer than 15 minutes and was stopped."),
            (ProcessRunnerError.outputTooLarge, .failed(status: 126), "The update printed more than 16 MiB and was stopped."),
            (CancellationError(), .failed(status: 126), "The update could not run to its end."),
        ]
        for (error, state, line) in endings {
            let runner = UpdateScriptRunner(fixture: "brew-outdated", update: .error(error))
            let log = LogCollector()
            #expect(await Self.updates(runner).run(ripgrep, recheck: BrewCheck(), onLog: log.onLog) == state)
            #expect(log.all.last == "$ brew upgrade --formula ripgrep\n" + line)
        }
        // The app's update runs in the checks' folder, environment and process groups (so a
        // timeout or a quit kills its whole group), with 15 minutes and 16 MiB.
        let groups = ProcessGroups()
        let checks = CheckProcessRunner(
            directory: URL(fileURLWithPath: "/tmp/none"), environment: ["PATH": CheckEnvironment.path], timeout: .seconds(60),
            outputLimit: CheckLimits.outputLimit, groups: groups)
        let standard = UpdateRunner.standard(checks: checks, tools: InitiativeFixtures.homebrew)
        let update = try #require(standard.runner as? CheckProcessRunner)
        #expect(update.timeout == .seconds(900) && update.outputLimit == 16 << 20)
        #expect(update.groups === groups && update.directory == checks.directory && update.environment == checks.environment)
        #expect((standard.checkRunner as? CheckProcessRunner)?.timeout == .seconds(60))
        let plain = UpdateRunner.standard(checks: CheckRunner(""), tools: InitiativeFixtures.homebrew)
        #expect(plain.runner is CheckRunner && plain.checkRunner is CheckRunner)
    }

    @Test func theCommandComesFromTheHostsOwnTableNotFromTheStoredSuggestion() async throws {
        let ripgrep = try await Self.item(BrewCheck(), fixture: "brew-outdated", subject: "ripgrep")
        // A tampered stored command never runs; neither does anything for an item whose card
        // showed no update.
        let tampered: [Suggestion.Action] = [
            .runUpdate(command: ["/bin/rm", "-rf", "/"]), .runUpdate(command: [Self.brew, "upgrade", "--formula", "ripgrep", "jq"]),
            .copyCommand([Self.brew, "upgrade", "--formula", "ripgrep"]), .none,
        ]
        for action in tampered {
            let runner = UpdateScriptRunner(fixture: "brew-outdated")
            let item = Self.suggestion(
                SuggestionFact(kind: .brewFormula, subject: "ripgrep", projectPath: nil, title: "", detail: "", urgency: .info,
                               facts: ripgrep.facts, action: action))
            #expect(await Self.updates(runner).run(item, recheck: BrewCheck(), onLog: { _ in }) == .refused("the command changed; the list was refreshed"))
            #expect(runner.calls.map(\.args) == [BrewCheck.arguments])
        }
        // An agent CLI is never updated here, even when a check reported it.
        let codex = Self.item(kind: .brewFormula, subject: "codex", facts: "0.172.0->0.180.0")
        let reported = ScriptedCheck("brew", .facts([SuggestionFact(
            kind: .brewFormula, subject: "codex", projectPath: nil, title: "", detail: "", urgency: .info, facts: "0.172.0->0.180.0",
            action: .none)], skipped: 0))
        let runner = UpdateScriptRunner(fixture: "brew-outdated")
        #expect(await Self.updates(runner).run(codex, recheck: reported, onLog: { _ in }) == .refused(UpdateRunner.Refusal.unsafe))
        #expect(runner.calls.isEmpty)
    }

    @Test func theTableRefusesNamesAndVersionsAToolCouldMisread() throws {
        let tools = InitiativeFixtures.homebrew
        let npm = try #require(UpdatePlan(kind: .npmGlobal))
        let brew = try #require(UpdatePlan(kind: .brewFormula))
        let pip = try #require(UpdatePlan(kind: .pipUser))
        #expect(npm.command(name: "typescript", facts: "5.4.0->5.6.2", tools: tools) == ["/opt/homebrew/bin/npm", "install", "-g", "typescript@5.6.2"])
        for version in ["latest", "next", "1.x", "1.X", "x"] {
            #expect(npm.command(name: "typescript", facts: "5.4.0->\(version)", tools: tools) == nil)
            #expect(pip.command(name: "requests", facts: "2.0->\(version)", tools: tools) == nil)
        }
        // Homebrew does not put a version in its command: any valid one will do.
        #expect(brew.command(name: "ripgrep", facts: "1->HEAD-abc", tools: tools) == [Self.brew, "upgrade", "--formula", "ripgrep"])
        for name in ["left-pad.tgz", "x.tar.gz", "--global", "a b"] { #expect(npm.command(name: name, facts: "1->2", tools: tools) == nil) }
        for name in ["formula.rb", "owner/formula", "/tmp/x", "./x", "@scope/x", "codex", "openai/tap/codex"] {
            #expect(brew.command(name: name, facts: "1->2", tools: tools) == nil)
        }
        #expect(pip.command(name: "evil.whl", facts: "1->2", tools: tools) == nil)
        #expect(npm.command(name: "typescript", facts: "1->2", tools: InitiativeFixtures.none) == nil)
        #expect(UpdatePlan.target(of: "1.0-->2") == "2")
        for facts in ["1->2->3", "->2", "1-2", "1>2", "1->", "1->2 && x", "1->-g"] { #expect(UpdatePlan.target(of: facts) == nil) }
        #expect(UpdatePlan(kind: .brewCask) == nil)
    }

    @Test func openSoftwareUpdateRunsOpenWithTheFixedURL() async {
        let runner = CheckRunner("")
        #expect(await Self.updates(runner).openSoftwareUpdate())
        #expect(runner.calls.last?.args == [UpdateRunner.softwareUpdateURL])
        #expect(runner.calls.last?.executable == "/usr/bin/open")
        #expect(runner.calls.count == 1)
        #expect(await !Self.updates(CheckRunner(status: 1, "")).openSoftwareUpdate())
        #expect(await !Self.updates(CheckRunner(.error(ProcessRunnerError.timedOut))).openSoftwareUpdate())
    }

    @Test func aRecordingCheckKeepsWhatItsRunFound() async {
        let base = ScriptedCheck("brew", kinds: [.brewFormula, .brewCask], interval: 60, .notInstalled)
        let recording = RecordingCheck(base)
        #expect(recording.result == nil)
        #expect((recording.id, recording.kinds, recording.interval) == ("brew", [.brewFormula, .brewCask], 60))
        #expect(await recording.run(CheckRunner(""), tools: InitiativeFixtures.none) == .notInstalled)
        #expect(recording.result == .notInstalled)
    }

    @Test func nothingIsTakenIntoTheLogOnceItFinished() {
        let sent = Mutex<[String]>([])
        let log = LiveLog(command: "$ brew upgrade ripgrep", interval: .zero) { tail in sent.withLock { $0.append(tail) } }
        log.finish(note: "done")
        log.append(Data("late line\n".utf8), from: .stdout)
        #expect(log.tail == "$ brew upgrade ripgrep\ndone")
        #expect(sent.withLock { $0 }.isEmpty)
    }
}

/// A streaming runner: the re-check gets the fixture, the update hands `chunks` over one by
/// one, then exits 0.
final class StreamingUpdateRunner: StreamingProcessRunning, Sendable {
    private let check: Data
    private let chunks: [(OutputPipe, String)]

    init(fixture: String, chunks: [(OutputPipe, String)]) {
        check = InitiativeFixtures.data(fixture)
        self.chunks = chunks
    }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        try await run(executable, args, stdin: stdin, onOutput: nil)
    }

    func run(_ executable: URL, _ args: [String], stdin: Data?, onOutput: OutputHandler?) async throws -> ProcessResult {
        guard !UpdateScriptRunner.checkArguments.contains(args) else { return ProcessResult(status: 0, stdout: check, stderr: Data()) }
        for (pipe, text) in chunks { onOutput?(pipe, Data(text.utf8)) }
        return ProcessResult(status: 0, stdout: Data(), stderr: Data())
    }
}

import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A runner that answers every call with one fixed reply and records what it was asked to run.
/// It never starts a process.
final class CheckRunner: ProcessRunning, Sendable {
    struct Call: Equatable {
        let executable: String
        let args: [String]
    }

    enum Reply: Sendable {
        case output(status: Int32, stdout: Data)
        case error(any Error)
    }

    private let reply: Reply
    private let recorded = Mutex<[Call]>([])

    init(_ reply: Reply) { self.reply = reply }
    convenience init(status: Int32 = 0, stdout: Data) { self.init(.output(status: status, stdout: stdout)) }
    convenience init(status: Int32 = 0, _ text: String) { self.init(status: status, stdout: Data(text.utf8)) }

    var calls: [Call] { recorded.withLock { $0 } }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        recorded.withLock { $0.append(Call(executable: executable.path, args: args)) }
        switch reply {
        case .output(let status, let stdout): return ProcessResult(status: status, stdout: stdout, stderr: Data("warn".utf8))
        case .error(let error): throw error
        }
    }
}

enum InitiativeFixtures {
    static func data(_ name: String) -> Data {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/initiative/\(name).json")
        return (try? Data(contentsOf: url)) ?? Data()
    }

    /// Every tool installed under Homebrew's Apple-silicon prefix.
    static let homebrew = ToolLocator(isExecutable: { $0.hasPrefix("/opt/homebrew/bin/") })
    static let none = ToolLocator(isExecutable: { _ in false })
}

@Suite struct PackageCheckTests {
    static let brew = "/opt/homebrew/bin/brew"
    static let checks: [any InitiativeCheck] = [BrewCheck(), NpmCheck(), PnpmCheck(), PipCheck()]

    func fixture(_ name: String) -> Data { InitiativeFixtures.data(name) }

    func facts(_ check: any InitiativeCheck, status: Int32 = 0, stdout: Data) async -> [SuggestionFact] {
        guard case .facts(let facts, _) = await check.run(CheckRunner(status: status, stdout: stdout), tools: InitiativeFixtures.homebrew)
        else { return [] }
        return facts
    }

    func fact(_ kind: Suggestion.Kind, _ name: String, _ from: String, _ to: String, _ source: String,
              _ action: Suggestion.Action) -> SuggestionFact {
        SuggestionFact(kind: kind, subject: name, projectPath: nil, title: "Update \(name)",
                       detail: "\(from) → \(to) (\(source))", urgency: .info, facts: "\(from)->\(to)", action: action)
    }

    @Test func brewFormulaeBecomeUpdateSuggestionsAndCasksCopyOnly() async {
        let facts = await facts(BrewCheck(), stdout: fixture("brew-outdated"))
        #expect(facts.first == SuggestionFact(
            kind: .brewFormula, subject: "ripgrep", projectPath: nil, title: "Update ripgrep",
            detail: "14.1.0 → 14.1.1 (Homebrew)", urgency: .info, facts: "14.1.0->14.1.1",
            action: .runUpdate(command: ["/opt/homebrew/bin/brew", "upgrade", "--formula", "ripgrep"])))
        #expect(facts.last?.action == .copyCommand(["brew", "upgrade", "--cask", "docker"]))
        // A tapped formula keeps its full name; the newest installed version is compared.
        #expect(facts == [
            facts[0],
            fact(.brewFormula, "hashicorp/tap/terraform", "1.9.5", "1.10.0", "Homebrew",
                 .runUpdate(command: [Self.brew, "upgrade", "--formula", "hashicorp/tap/terraform"])),
            fact(.brewCask, "docker", "4.30.0", "4.31.0", "Homebrew cask", .copyCommand(["brew", "upgrade", "--cask", "docker"])),
        ])
    }

    @Test func pinnedFormulaeAndTheAgentCLIsAreLeftOutWithoutCounting() async {
        // jq is pinned (brew would not upgrade it); codex and claude-code are the agent
        // inventory's to report (spec §17.1, ruling R37): never a package nudge here.
        let result = await BrewCheck().run(CheckRunner(stdout: fixture("brew-outdated")), tools: InitiativeFixtures.homebrew)
        guard case .facts(let facts, let skipped) = result else { Issue.record("\(result)"); return }
        #expect(skipped == 0)
        #expect(!facts.contains { ["jq", "codex", "claude-code"].contains($0.subject) })
    }

    @Test func theCheckRunsExactlyItsReadOnlyCommand() async throws {
        let runner = CheckRunner(stdout: fixture("brew-outdated"))
        _ = await BrewCheck().run(runner, tools: InitiativeFixtures.homebrew)
        #expect(runner.calls == [CheckRunner.Call(executable: Self.brew, args: ["outdated", "--json=v2"])])
        let expected: [String: (String, [String])] = [
            "npm": ("/opt/homebrew/bin/npm", ["outdated", "-g", "--json"]),
            "pnpm": ("/opt/homebrew/bin/pnpm", ["outdated", "-g", "--format", "json"]),
            "pip": ("/opt/homebrew/bin/python3", ["-E", "-m", "pip", "list", "--user", "--outdated", "--format=json"]),
        ]
        for check in Self.checks.dropFirst() {
            let runner = CheckRunner("{}")
            _ = await check.run(runner, tools: InitiativeFixtures.homebrew)
            let (path, args) = try #require(expected[check.id])
            #expect(runner.calls == [CheckRunner.Call(executable: path, args: args)])
        }
    }

    @Test func aHostileEntryIsSkippedAndCountedAndTheRestKept() async {
        let json = """
            {"formulae": [
              {"name": "ripgrep", "installed_versions": ["14.1.0"], "current_version": "14.1.1", "pinned": false},
              {"name": "--formula=x", "installed_versions": ["1"], "current_version": "2", "pinned": false},
              {"name": "a; rm -rf ~", "installed_versions": ["1"], "current_version": "2"},
              {"name": "ok", "installed_versions": ["1.0 && x"], "current_version": "2"},
              {"name": "ok", "installed_versions": ["1"], "current_version": "$(x)"},
              {"name": "ok", "installed_versions": [], "current_version": "2"},
              {"name": 7, "installed_versions": "1", "current_version": "2"},
              "not an object"
            ], "casks": [{"name": "Docker", "installed_versions": "1", "current_version": "2"}]}
            """
        let result = await BrewCheck().run(CheckRunner(json), tools: InitiativeFixtures.homebrew)
        let rg = fact(.brewFormula, "ripgrep", "14.1.0", "14.1.1", "Homebrew",
                      .runUpdate(command: [Self.brew, "upgrade", "--formula", "ripgrep"]))
        #expect(result == .facts([rg], skipped: 8))
    }

    @Test func textBeforeTheJSONANonZeroExitATimeoutAndGarbageAllFailQuietly() async {
        let replies: [(CheckRunner.Reply, String)] = [
            (.output(status: 0, stdout: Data("Warning: brew is outdated\n{\"formulae\": []}".utf8)), "brew printed something that is not JSON"),
            (.output(status: 1, stdout: fixture("brew-outdated")), "brew exited with status 1"),
            (.error(ProcessRunnerError.timedOut), "brew timed out"),
            (.output(status: 0, stdout: Data([0xFF, 0x00, 0x7B])), "brew printed something that is not JSON"),
            (.output(status: 0, stdout: Data("[1, 2]".utf8)), "brew printed an unexpected shape"),
            (.output(status: 0, stdout: Data("{\"formulae\": 3}".utf8)), "brew printed an unexpected shape"),
            (.error(ProcessRunnerError.outputTooLarge), "brew printed more than \(CheckLimits.outputLimit) bytes"),
            (.error(CocoaError(.fileNoSuchFile)), "brew could not run"),
            (.output(status: 0, stdout: Data(repeating: 0x20, count: CheckLimits.outputLimit + 1)), "brew printed more than \(CheckLimits.outputLimit) bytes"),
        ]
        for (reply, message) in replies {
            #expect(await BrewCheck().run(CheckRunner(reply), tools: InitiativeFixtures.homebrew) == .failed(message))
        }
    }

    @Test func emptyOutputMeansNothingIsOutdated() async {
        for check in Self.checks {
            #expect(await check.run(CheckRunner(" \n"), tools: InitiativeFixtures.homebrew) == .facts([], skipped: 0))
        }
        #expect(await BrewCheck().run(CheckRunner("{}"), tools: InitiativeFixtures.homebrew) == .facts([], skipped: 0))
    }

    @Test func aMissingToolIsNotInstalled() async {
        for check in Self.checks {
            let runner = CheckRunner(stdout: fixture("brew-outdated"))
            #expect(await check.run(runner, tools: InitiativeFixtures.none) == .notInstalled)
            #expect(runner.calls.isEmpty)
        }
    }

    @Test func eachCheckDeclaresItsIdKindsAndDailyInterval() {
        #expect(Self.checks.map(\.id) == ["brew", "npm", "pnpm", "pip"])
        #expect(Self.checks.map(\.kinds) == [[.brewFormula, .brewCask], [.npmGlobal], [.pnpmGlobal], [.pipUser]])
        #expect(Self.checks.allSatisfy { $0.interval == 24 * 3600 })
        #expect(CheckLimits.timeout == .seconds(60))
        #expect(CheckLimits.outputLimit == 1 << 20)
    }

    @Test func noCheckCommandContainsInstallUpgradeOrSudo() {
        let allCheckArguments = [BrewCheck.arguments, NpmCheck.arguments, PnpmCheck.arguments, PipCheck.arguments]
        for c in allCheckArguments { #expect(!c.contains { ["install", "upgrade", "add", "sudo"].contains($0) }) }
        #expect(BrewCheck.upgrade("ripgrep") == ["upgrade", "--formula", "ripgrep"])
        #expect(NpmCheck.install("node-gyp", "11.0.0") == ["install", "-g", "node-gyp@11.0.0"])
        #expect(PnpmCheck.add("typescript", "5.6.2") == ["add", "-g", "typescript@5.6.2"])
        #expect(PipCheck.upgrade("requests", "2.32.3") == ["-E", "-m", "pip", "install", "--user", "--upgrade", "requests==2.32.3"])
    }
}

@Suite struct NodeAndPipCheckTests {
    let tools = InitiativeFixtures.homebrew

    func fact(_ kind: Suggestion.Kind, _ name: String, _ from: String, _ to: String, _ source: String,
              _ command: [String]) -> SuggestionFact {
        SuggestionFact(kind: kind, subject: name, projectPath: nil, title: "Update \(name)",
                       detail: "\(from) → \(to) (\(source))", urgency: .info, facts: "\(from)->\(to)",
                       action: .runUpdate(command: command))
    }

    @Test func npmPnpmAndPipParseTheirOwnShapes() async {
        // npm and pnpm exit 1 when something is outdated: that is success.
        let npm = await NpmCheck().run(CheckRunner(status: 1, stdout: InitiativeFixtures.data("npm-outdated")), tools: tools)
        #expect(npm == .facts([
            fact(.npmGlobal, "node-gyp", "10.1.0", "11.0.0", "npm", ["/opt/homebrew/bin/npm", "install", "-g", "node-gyp@11.0.0"]),
        ], skipped: 0))
        let pnpm = await PnpmCheck().run(CheckRunner(status: 1, stdout: InitiativeFixtures.data("pnpm-outdated")), tools: tools)
        #expect(pnpm == .facts([
            fact(.pnpmGlobal, "typescript", "5.4.0", "5.6.2", "pnpm", ["/opt/homebrew/bin/pnpm", "add", "-g", "typescript@5.6.2"]),
        ], skipped: 0))
        // pip names are case-insensitive: they are shown and used in lower case.
        let pip = await PipCheck().run(CheckRunner(stdout: InitiativeFixtures.data("pip-outdated")), tools: tools)
        let python = "/opt/homebrew/bin/python3"
        #expect(pip == .facts([
            fact(.pipUser, "pyyaml", "6.0.1", "6.0.2", "pip", [python, "-E", "-m", "pip", "install", "--user", "--upgrade", "pyyaml==6.0.2"]),
            fact(.pipUser, "requests", "2.31.0", "2.32.3", "pip", [python, "-E", "-m", "pip", "install", "--user", "--upgrade", "requests==2.32.3"]),
        ], skipped: 0))
    }

    @Test func nodeEntriesAreValidatedAndSortedByName() async {
        let json = """
            {"zx": {"current": "7.0.0", "latest": "8.0.0"}, "-g": {"current": "1", "latest": "2"},
             "a": {"current": "1", "latest": "2 && x"}, "b": {"latest": "2"}, "c": "1.0",
             "error": {"current": "1.0.0", "latest": "1.0.1"}, "@openai/codex": {"current": "0.172.0", "latest": "0.180.0"}}
            """
        let result = await NpmCheck().run(CheckRunner(status: 1, json), tools: tools)
        let npm = "/opt/homebrew/bin/npm"
        #expect(result == .facts([
            fact(.npmGlobal, "error", "1.0.0", "1.0.1", "npm", [npm, "install", "-g", "error@1.0.1"]),
            fact(.npmGlobal, "zx", "7.0.0", "8.0.0", "npm", [npm, "install", "-g", "zx@8.0.0"]),
        ], skipped: 4))
    }

    @Test func aNodeErrorReportOrAnotherExitFails() async {
        let error = #"{"error": {"code": "ENOTFOUND", "summary": "request failed"}}"#
        #expect(await NpmCheck().run(CheckRunner(status: 1, error), tools: tools) == .failed("npm reported an error"))
        #expect(await PnpmCheck().run(CheckRunner(status: 1, error), tools: tools) == .failed("pnpm reported an error"))
        #expect(await NpmCheck().run(CheckRunner(status: 2, "{}"), tools: tools) == .failed("npm exited with status 2"))
        #expect(await PnpmCheck().run(CheckRunner("[]"), tools: tools) == .failed("pnpm printed an unexpected shape"))
        #expect(await NpmCheck().run(CheckRunner("{}"), tools: tools) == .facts([], skipped: 0))
    }

    @Test func pipEntriesAreValidatedAndPipMustExitZero() async {
        let json = """
            [{"name": "Requests", "version": "2.31.0", "latest_version": "2.32.3"},
             {"name": "--index-url=x", "version": "1", "latest_version": "2"},
             {"name": "ok", "version": "1", "latest_version": "-2"},
             {"name": "same", "version": "1", "latest_version": "1"},
             {"name": "K\u{212A}", "version": "1", "latest_version": "2"},
             {"version": "1"}, 3]
            """
        let python = "/opt/homebrew/bin/python3"
        #expect(await PipCheck().run(CheckRunner(json), tools: tools) == .facts([
            fact(.pipUser, "requests", "2.31.0", "2.32.3", "pip", [python, "-E", "-m", "pip", "install", "--user", "--upgrade", "requests==2.32.3"]),
        ], skipped: 5))
        #expect(await PipCheck().run(CheckRunner(status: 1, "[]"), tools: tools) == .failed("pip exited with status 1"))
        #expect(await PipCheck().run(CheckRunner("{}"), tools: tools) == .failed("pip printed an unexpected shape"))
    }

    @Test func pipUsesTheFirstPythonCandidateFound() async {
        let runner = CheckRunner("[]")
        let tools = ToolLocator(isExecutable: { $0 == "/Library/Developer/CommandLineTools/usr/bin/python3" })
        #expect(await PipCheck().run(runner, tools: tools) == .facts([], skipped: 0))
        #expect(runner.calls.map(\.executable) == ["/Library/Developer/CommandLineTools/usr/bin/python3"])
    }
}

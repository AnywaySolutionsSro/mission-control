import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

@Suite struct AgentInventoryTests {
    private func inventory(
        _ cli: CLIRunner, executables: Set<String>, home: String = "/home/me", searchPath: String? = nil,
        versionFile: String? = nil, configured: [AgentKind: String] = [:]
    ) -> AgentInventory {
        AgentInventory(
            runner: cli,
            environment: .init(
                home: home, isExecutable: { executables.contains($0) },
                readFile: { _, _ in versionFile.map { Data($0.utf8) } }, searchPath: { searchPath }),
            configured: configured)
    }

    @Test func probesBothAgentsReadOnly() async {
        let cli = CLIRunner()
        let codex = "/home/me/.local/bin/codex"
        LifecycleHarness.answerHealthy(cli, codex: codex)
        let inventory = inventory(
            cli, executables: [Fake.claude, codex], versionFile: #"{"latest_version":"0.173.0"}"#,
            configured: [.claude: Fake.claude])
        #expect(await inventory.current().isEmpty)
        #expect(await inventory.catalog(for: .codex) == .codexFallback)
        #expect(await inventory.catalog(for: .claude) == .claude)
        let probes = await inventory.refresh()
        #expect(probes.map(\.agent) == [.claude, .codex])
        let claude = probes[0]
        #expect(claude.path == Fake.claude && claude.installed && claude.usable)
        #expect(claude.version?.description == "2.1.332")
        #expect(claude.loggedIn == true)
        #expect(claude.loginExpiresAt == AgentInventory.isoDate("2026-12-16T09:40:57.522Z"))
        #expect(claude.updateAvailable == nil)
        let codexProbe = probes[1]
        #expect(codexProbe.loggedIn == true)
        #expect(codexProbe.latestVersion?.description == "0.173.0")
        #expect(codexProbe.updateAvailable == true)
        #expect(codexProbe.catalog.models.map(\.id) == ["gpt-6.2-sol"])
        // Only read-only commands, never a login, logout or update.
        #expect(Set(cli.calls) == [
            [Fake.claude, "--version"], [Fake.claude, "auth", "status", "--json"],
            [codex, "--version"], [codex, "login", "status"], [codex, "debug", "models"],
        ])
        // The model list is read once per version.
        await inventory.refresh()
        #expect(cli.calls.filter { $0.last == "models" }.count == 1)
        await inventory.setLoggedIn(.codex, false)
        #expect(await inventory.probe(.codex)?.loggedIn == false)
    }

    /// A state told before the agent was ever probed has no probe to land on: the probe
    /// under way then says what it found.
    @Test func aStateToldBeforeTheFirstProbeLeavesThatProbesAnswer() async throws {
        let cli = CLIRunner()
        LifecycleHarness.answerHealthy(cli, codex: "/home/me/.local/bin/codex")
        let told = Mutex<AgentInventory?>(nil)
        let runner = HookedRunner(cli) { args in
            guard args == ["auth", "status", "--json"], let inventory = told.withLock({ $0 }) else { return }
            told.withLock { $0 = nil }
            await inventory.setLoggedIn(.claude, false)
        }
        let inventory = AgentInventory(
            runner: runner,
            environment: .init(home: "/home/me", isExecutable: { $0 == Fake.claude }, readFile: { _, _ in nil }, searchPath: { nil }),
            configured: [.claude: Fake.claude])
        told.withLock { $0 = inventory }
        let probes = await inventory.refresh()
        #expect(told.withLock { $0 } == nil, "the state was told while the probe ran")
        #expect(probes.first?.agent == .claude && probes.first?.loggedIn == true)
    }

    @Test func aMissingOrBrokenAgentIsReportedAsSuch() async {
        let cli = CLIRunner()
        cli.answer(["/opt/homebrew/bin/claude", "--version"], .ok("garbage"))
        let inventory = inventory(cli, executables: ["/opt/homebrew/bin/claude"])
        let probes = await inventory.refresh()
        #expect(probes[0].installed && !probes[0].usable && probes[0].loggedIn == nil)
        #expect(!probes[1].installed && probes[1].catalog == .codexFallback)
        #expect(cli.calls == [["/opt/homebrew/bin/claude", "--version"]])
    }

    @Test func theLoginShellPathIsSearchedLast() async {
        let cli = CLIRunner()
        let inventory = inventory(cli, executables: ["/custom/bin/codex", "relative/codex"], searchPath: "relative:/custom/bin")
        #expect(await inventory.locate(.codex) == "/custom/bin/codex")
        #expect(await inventory.locate(.claude) == nil)
    }

    /// Z3 M-4: the inventory shows the agent a launch runs. A configured path that is not
    /// executable (or not absolute) reads as not installed, whatever else is on the Mac; only
    /// an agent the config names none for is searched for.
    @Test func aConfiguredAgentIsTheOnlyOneProbed() async {
        let cli = CLIRunner()
        let elsewhere = ["/opt/homebrew/bin/claude", "/opt/homebrew/bin/codex", "/custom/bin/claude"]
        let named = inventory(
            cli, executables: Set(elsewhere), searchPath: "/custom/bin",
            configured: [.claude: "/nowhere/claude", .codex: "relative/codex"])
        #expect(await named.locate(.claude) == nil)
        #expect(await named.locate(.codex) == nil)
        let probes = await named.refresh()
        #expect(probes.allSatisfy { !$0.installed })
        #expect(cli.calls.isEmpty)
        let unnamed = inventory(cli, executables: Set(elsewhere), configured: [.claude: "/custom/bin/claude"])
        #expect(await unnamed.locate(.claude) == "/custom/bin/claude")
        #expect(await unnamed.locate(.codex) == "/opt/homebrew/bin/codex")
    }

    @Test func signInStatesAreReadStrictly() {
        #expect(AgentInventory.signInState(status: 0) == true)
        #expect(AgentInventory.signInState(status: 1) == false)
        #expect(AgentInventory.signInState(status: 2) == nil)
        #expect(AgentInventory.claudeAuth(status: 1, json: Data()) == (false, nil))
        #expect(AgentInventory.claudeAuth(status: 0, json: Data(#"{"loggedIn":false}"#.utf8)) == (false, nil))
        #expect(AgentInventory.claudeAuth(status: 0, json: Data("[]".utf8)) == (true, nil))
        #expect(AgentInventory.claudeAuth(status: 0, json: Data(#"{"loginExpiresAt":"2026-12-16T09:40:57Z"}"#.utf8)).1
            == AgentInventory.isoDate("2026-12-16T09:40:57Z"))
        #expect(AgentInventory.claudeAuth(status: 9, json: Data()) == (nil, nil))
        #expect(AgentInventory.isoDate("yesterday") == nil)
        #expect(AgentInventory.isoDate(String(repeating: "1", count: 65)) == nil)
    }

    @Test func unansweredOrOddCodexChecksAreUnknown() async {
        let cli = CLIRunner()
        let codex = "/home/me/.local/bin/codex"
        cli.answer([codex, "--version"], .ok("codex-cli 0.172.0"))
        cli.fail([codex, "login", "status"])
        cli.answer([codex, "debug", "models"], .ok("not json"))
        for file in [nil, "{", #"{"latest_version":7}"#] {
            let probes = await inventory(cli, executables: [codex], versionFile: file).refresh()
            #expect(probes[1].loggedIn == nil)
            #expect(probes[1].latestVersion == nil && probes[1].updateAvailable == nil)
            #expect(probes[1].catalog == .codexFallback)
        }
        cli.fail([Fake.claude, "auth", "status", "--json"])
        cli.answer([Fake.claude, "--version"], .ok("2.1.332"))
        let probes = await inventory(cli, executables: [Fake.claude], configured: [.claude: Fake.claude]).refresh()
        #expect(probes[0].usable && probes[0].loggedIn == nil)
    }
}

@Suite struct ConversationIndexTests {
    private let home: String
    private let project = "/Users/me/code/my_app"

    init() throws {
        home = realTemporaryDirectory() + "/mc-ci-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    }

    private func write(_ path: String, _ lines: [String], modified: TimeInterval) throws {
        let url = URL(fileURLWithPath: home + "/" + path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: url.path)
    }

    @Test func claudeTranscriptsOfTheProjectAreListedNewestFirst() throws {
        defer { try? FileManager.default.removeItem(atPath: home) }
        #expect(ConversationIndex.claudeDirectoryName(project) == "-Users-me-code-my-app")
        #expect(ConversationIndex.claudeDirectoryName("/a/é") == "-a--")
        let dir = ".claude/projects/-Users-me-code-my-app/"
        let first = "11111111-1111-4111-8111-111111111111"
        let second = "22222222-2222-4222-8222-222222222222"
        try write(dir + first + ".jsonl", [
            "{broken",
            #"{"type":"user","isMeta":true,"message":{"content":"meta"}}"#,
            #"{"type":"user","message":{"content":"<command-name>/model</command-name>"}}"#,
            #"{"type":"user","message":{"content":"[Request interrupted by user]"}}"#,
            #"{"type":"user","message":{"content":"   "}}"#,
            #"{"type":"user","message":{"content":"fix the \u001b[31mlogin bug please"}}"#,
            #"{"type":"user","message":{"content":"second prompt"}}"#,
        ], modified: 100)
        try write(dir + second + ".jsonl", [#"{"type":"assistant"}"#], modified: 200)
        try write(dir + "not-a-uuid.jsonl", ["{}"], modified: 300)
        try write(dir + "notes.txt", ["{}"], modified: 300)
        try FileManager.default.createSymbolicLink(
            atPath: home + "/" + dir + "33333333-3333-4333-8333-333333333333.jsonl",
            withDestinationPath: home + "/" + dir + first + ".jsonl")
        let index = ConversationIndex(home: home)
        let listed = index.claude(projectPath: project)
        #expect(listed == [
            ConversationSummary(id: second, agent: .claude, firstPrompt: nil, modifiedAt: Date(timeIntervalSince1970: 200)),
            ConversationSummary(id: first, agent: .claude, firstPrompt: "fix the login bug please", modifiedAt: Date(timeIntervalSince1970: 100)),
        ])
        #expect(index.contains(agent: .claude, projectPath: project, id: first))
        #expect(!index.contains(agent: .claude, projectPath: "/other", id: first))
        #expect(index.list(projectPath: project).count == 2)
    }

    @Test func codexRolloutsOfTheProjectAreListed() throws {
        defer { try? FileManager.default.removeItem(atPath: home) }
        let mine = "019a2b3c-4d5e-7f60-8a9b-0c1d2e3f4a5b"
        let legacy = "019a2b3c-4d5e-7f60-8a9b-0c1d2e3f4a5c"
        let meta = { (id: String, cwd: String) in
            #"{"type":"session_meta","payload":{"id":"\#(id)","cwd":"\#(cwd)"}}"#
        }
        try write(".codex/sessions/2026/11/28/rollout-2026-11-28T10-00-00-\(mine).jsonl", [
            meta(mine, project),
            #"{"type":"event_msg","payload":{"type":"task_started"}}"#,
            #"{"type":"response_item","payload":{"type":"message"}}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage"}}}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[]}}}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"text","text":"add"},{"type":"text","text":"tests"}]}}}"#,
        ], modified: 500)
        try write(".codex/sessions/2026/11/27/rollout-2026-11-27T10-00-00-\(legacy).jsonl", [
            meta(legacy, project),
            #"{"type":"event_msg","payload":{"type":"user_message","message":"old style"}}"#,
        ], modified: 400)
        try write(".codex/sessions/2026/11/27/rollout-2026-11-27T09-00-00-x.jsonl", [meta(mine, "/elsewhere")], modified: 300)
        try write(".codex/sessions/2026/11/27/rollout-bad.jsonl", [#"{"type":"turn_context"}"#], modified: 300)
        try write(".codex/sessions/2026/11/26/rollout-empty.jsonl", [meta(legacy, "relative")], modified: 300)
        try write(".codex/sessions/2026/11/26/rollout-noprompt.jsonl", [meta("00000000-0000-4000-8000-000000000001", project)], modified: 50)
        try write(".codex/sessions/2026/xx/01/rollout-ignored.jsonl", [meta(mine, project)], modified: 300)
        try write(".codex/sessions/2026/11/26/notes.txt", ["x"], modified: 300)
        let index = ConversationIndex(home: home)
        #expect(index.codex(projectPath: project) == [
            ConversationSummary(id: mine, agent: .codex, firstPrompt: "add tests", modifiedAt: Date(timeIntervalSince1970: 500)),
            ConversationSummary(id: legacy, agent: .codex, firstPrompt: "old style", modifiedAt: Date(timeIntervalSince1970: 400)),
            ConversationSummary(
                id: "00000000-0000-4000-8000-000000000001", agent: .codex, firstPrompt: nil,
                modifiedAt: Date(timeIntervalSince1970: 50)),
        ])
        #expect(index.contains(agent: .codex, projectPath: project, id: legacy))
        #expect(ConversationIndex(home: home + "/none").list(projectPath: project).isEmpty)
    }

    @Test func listingsAreBounded() throws {
        defer { try? FileManager.default.removeItem(atPath: home) }
        for day in 1...30 {
            let id = String(format: "00000000-0000-4000-8000-%012d", day)
            try write(
                String(format: ".codex/sessions/2026/10/%02d/rollout-%@.jsonl", day, id),
                [#"{"type":"session_meta","payload":{"id":"\#(id)","cwd":"\#(project)"}}"#], modified: TimeInterval(day))
        }
        #expect(ConversationIndex(home: home).codex(projectPath: project).count == ConversationIndex.maxItems)
    }
}

/// Runs `before` with each command's arguments, then answers as `inner`.
private final class HookedRunner: ProcessRunning, Sendable {
    let inner: CLIRunner
    let before: @Sendable ([String]) async -> Void

    init(_ inner: CLIRunner, before: @escaping @Sendable ([String]) async -> Void) {
        self.inner = inner
        self.before = before
    }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        await before(args)
        return try await inner.run(executable, args, stdin: stdin)
    }
}

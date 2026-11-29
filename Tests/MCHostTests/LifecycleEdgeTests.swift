import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The less travelled paths of the lifecycle code.
@Suite struct LifecycleEdgeTests {
    @Test func otherMessagesAreNotLifecycleRequests() async throws {
        try await withLifecycle { h in
            #expect(await h.engine.handleLifecycle(.listProjects).isEmpty)
        }
    }

    @Test func aBrokenStoreHasNoSessions() async throws {
        try await withLifecycle { h in
            try h.store.rawDatabase.execute("DROP TABLE sessions")
            #expect(await h.engine.storedSessions().isEmpty)
            #expect(await h.engine.lifecycleGreeting().isEmpty)
        }
    }

    @Test func theGreetingListsSessionsInOrder() async throws {
        try await withLifecycle { h in
            try await h.addSession(id: "b")
            try await h.addSession(id: "a")
            await h.engine.announceLifecycle(of: ["b", "a"])
            let ids = await h.engine.lifecycleGreeting().compactMap { message -> String? in
                if case .sessionLifecycle(let state) = message { return state.sessionId }
                return nil
            }
            #expect(ids == ["a", "b"])
        }
    }

    @Test func curatedCatalogsPerAgent() {
        #expect(ModelCatalog.curated(for: .codex) == .codexFallback)
        #expect(ModelCatalog.curated(for: .claude) == .claude)
    }

    @Test func cancellingNothingDoesNothing() async {
        let tmux = FakeTmux()
        let coordinator = LoginCoordinator(tmux: TmuxController(runner: tmux, tmux: URL(fileURLWithPath: "/t"), server: "mc-fake"))
        await coordinator.cancel(.claude)
        #expect(tmux.calls.isEmpty)
        #expect(await coordinator.state(.claude) == nil)
        #expect(LoginCoordinator.windowName(.codex) == "login-codex")
    }

    @Test func aFailingModelListKeepsTheCuratedOne() async {
        let cli = CLIRunner()
        let codex = "/h/.local/bin/codex"
        cli.answer([codex, "--version"], .ok("codex-cli 0.172.0"))
        cli.answer([codex, "debug", "models"], .ok(status: 2))
        let inventory = AgentInventory(runner: cli, environment: .init(home: "/h", isExecutable: { $0 == codex }))
        #expect(await inventory.refresh()[1].catalog == .codexFallback)
    }

    /// The app's wiring: real file checks, the default sleep, no Codex launcher yet.
    @Test func theStandardWiring() async throws {
        let home = realTemporaryDirectory() + "/mc-sw-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let tmux = FakeTmux()
        tmux.screens("login-claude", ["visit: https://claude.ai/oauth/x"])
        let lifecycle = AgentLifecycle.standard(
            runner: tmux, updateRunner: CLIRunner(), tmuxPath: "/t", claudePath: home + "/claude", home: home,
            searchPath: { nil })
        let probes = await lifecycle.inventory.refresh()
        #expect(probes.allSatisfy { !$0.installed })
        try await lifecycle.sleep(.zero)
        let request = CodexLaunchRequest(codexPath: "/c", hookBinary: URL(fileURLWithPath: "/h"), projectPath: "/p", mode: .rules)
        #expect(try lifecycle.codexLaunch(request)?.first == "/c")
        let login = try await lifecycle.login.begin(
            agent: .claude, command: ["/c"], cwd: URL(fileURLWithPath: home), env: [:])
        #expect(login.url == "https://claude.ai/oauth/x")
        #expect(lifecycle.timing == .standard)
    }

    @Test func conversationEdges() throws {
        let home = realTemporaryDirectory() + "/mc-ce-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: home) }
        let project = "/p/app"
        let day = home + "/.codex/sessions/2026/01/01"
        try FileManager.default.createDirectory(atPath: day, withIntermediateDirectories: true)
        for n in 0...ConversationIndex.maxRolloutsOpened {
            let id = String(format: "00000000-0000-4000-8000-%012d", n)
            let lines = [
                #"{"type":"session_meta","payload":{"id":"\#(id)","cwd":"/elsewhere"}}"#,
            ]
            try Data(lines.joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: day + "/rollout-\(id).jsonl"))
        }
        try Data(#"{"type":"session_meta","payload":{"id":"00000000-0000-4000-8000-999999999999","cwd":"/p/app"}}"#.utf8 + "\n".utf8
            + #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage"}}}"#.utf8)
            .write(to: URL(fileURLWithPath: day + "/rollout-zzzz.jsonl"))
        let index = ConversationIndex(home: home)
        let found = index.codex(projectPath: project)
        #expect(found.map(\.firstPrompt) == [nil])

        let claude = home + "/.claude/projects/-p-app"
        try FileManager.default.createDirectory(atPath: claude, withIntermediateDirectories: true)
        let locked = claude + "/11111111-1111-4111-8111-111111111111.jsonl"
        try Data("{}".utf8).write(to: URL(fileURLWithPath: locked))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked)
        #expect(index.claude(projectPath: project).map(\.firstPrompt) == [nil])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked)
        try Data().write(to: URL(fileURLWithPath: locked))
        #expect(index.claude(projectPath: project).map(\.firstPrompt) == [nil])
    }
}

private extension Data {
    static func + (lhs: Data, rhs: String.UTF8View) -> Data {
        lhs + Data(rhs)
    }
}

private extension String.UTF8View {
    static func + (lhs: String.UTF8View, rhs: String.UTF8View) -> Data {
        Data(lhs) + Data(rhs)
    }
}

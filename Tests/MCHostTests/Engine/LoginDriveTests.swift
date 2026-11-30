import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// I5 (spec §6.7, §9.3, R14): Codex signs in through `account/login/start` on a short-lived
/// app-server; Claude through `claude auth login` in a window the host never types into or
/// reads.
@Suite(.timeLimit(.minutes(2))) struct LoginDriveTests {
    static let authURL = "https://auth.openai.com/oauth/authorize?state=abc&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback"
    static let loginId = "00000000-0000-4000-8000-0000000000a1"
    typealias S = CodexStep

    /// Codex's sign-in up to its `account/login/start` request (no reply yet).
    static let asking: [AgentScript.Step] = [
        S.expect("initialize"), S.reply(["userAgent": "octopod/0.172.0"]), .expect(["method": "initialized"], capture: [:]),
        S.expect("account/login/start"),
    ]

    /// The whole sign-in: the reply naming `url`, then its end (`success`), or no end (nil).
    static func script(url: String = authURL, success: Bool? = true) -> [AgentScript.Step] {
        let reply = S.reply(["type": "chatgpt", "loginId": .string(loginId), "authUrl": .string(url)])
        let end = success.map { S.note("account/login/completed", ["loginId": .string(loginId), "success": .bool($0)]) }
        return asking + [reply] + (end.map { [$0] } ?? [])
    }

    static let fixture = script()

    /// What the app's environment may hold and no sign-in may pass on.
    static let keys = [
        "OPENAI_API_KEY": "sk-never", "CODEX_API_KEY": "never", "CODEX_HOME": "/elsewhere", "ANTHROPIC_API_KEY": "never",
    ]
    static let signedOut = ProcessResult.ok(#"{"loggedIn":false}"#)
    static let signedIn = ProcessResult.ok(#"{"loggedIn":true}"#)

    /// Looks every millisecond, gives up after `polls` of them.
    static func timing(polls: Int = 20_000) -> LifecycleTiming {
        LifecycleTiming(
            inventoryInterval: 60, exitPoll: .milliseconds(1), exitPolls: 3, loginPoll: .milliseconds(1), loginPolls: polls,
            settle: .milliseconds(1))
    }

    /// A lifecycle harness whose Codex runs `steps`.
    static func harness(
        codex steps: [AgentScript.Step] = fixture, timing: LifecycleTiming = timing()
    ) throws -> (LifecycleHarness, Recorder) {
        let (runtime, recorder) = ScriptedRuntime.runtime(scripts: ["codex": AgentScript(steps: steps)], clock: { Date() })
        return (try LifecycleHarness(timing: timing, runtime: runtime, environment: keys), recorder)
    }

    static func failed(_ agent: AgentKind, _ reason: String) -> @Sendable (ServerMessage) -> Bool {
        { $0 == .loginFailed(agent: agent, reason: reason) }
    }

    /// Nothing ever looks at or types into a pane.
    static func expectNoPaneUse(_ h: LifecycleHarness) {
        let verbs = Set(h.tmux.calls.compactMap(\.first))
        #expect(verbs.isDisjoint(with: ["capture-pane", "send-keys", "display-message", "paste-buffer"]))
    }

    // MARK: Codex

    @Test func codexAnswersTheAddressAndCompletesOnTheNotification() async throws {
        let (h, recorder) = try Self.harness()
        defer { h.cleanup() }
        let client = await h.subscribe()
        #expect(await h.engine.handle(.beginLogin(agent: .codex)).isEmpty)
        let expires = h.clock.now.addingTimeInterval(600)
        #expect(await client.waitForMessage { $0 == .loginPrompt(agent: .codex, url: Self.authURL, userCode: nil, expiresAt: expires) })
        #expect(await client.waitForMessage { $0 == .loginCompleted(agent: .codex) })
        let spec = try #require(recorder.transportSpecs.first)
        #expect(spec.executable.path == h.codex)
        #expect(spec.arguments == CodexLaunch.arguments)
        #expect(spec.workingDirectory.path == h.home)
        #expect(spec.environment["BROWSER"] == "/usr/bin/true")
        // No key and no other Codex home reaches the sign-in, though the app's environment has them.
        for key in Self.keys.keys {
            #expect(spec.environment[key] == nil, "\(key)")
        }
        #expect(spec.environment["HOME"]?.hasSuffix("/agent-home") == true)
        #expect(recorder.transport?.written.compactMap { $0["method"]?.stringValue }
            == ["initialize", "initialized", "account/login/start"])
        // No window for Codex, and nothing left running.
        #expect(!h.tmux.calls.contains { $0.first == "new-session" })
        #expect(await eventually { await !(h.engine.lifecycle?.login.isActive(.codex) ?? true) })
        #expect(await h.engine.lifecycle?.inventory.probe(.codex)?.loggedIn == true)
    }

    @Test func aCodexSignInThatFailsOrCannotStartSaysSo() async throws {
        let (h, _) = try Self.harness(codex: Self.script(success: false))
        defer { h.cleanup() }
        let client = await h.subscribe()
        _ = await h.engine.handle(.beginLogin(agent: .codex))
        #expect(await client.waitForMessage(Self.failed(.codex, HostEngine.codexLoginFailedReason)))
        #expect(!client.messages.contains(.loginCompleted(agent: .codex)))

        let (gone, _) = try Self.harness(codex: [.exit(1, stderr: "no")])
        defer { gone.cleanup() }
        let watcher = await gone.subscribe()
        #expect(await gone.engine.handle(.beginLogin(agent: .codex)).isEmpty)
        #expect(await watcher.waitForMessage(Self.failed(.codex, HostEngine.codexLoginNotStartedReason)))
        #expect(!watcher.messages.contains { if case .loginPrompt = $0 { true } else { false } })
    }

    /// Only a page on OpenAI's sign-in host is passed on; any other fails closed, and Codex is stopped.
    @Test(arguments: [
        "https://auth.example/oauth/authorize", "https://auth.openai.com.evil.example/x", "https://auth.openai.com:8443/x",
    ])
    func aCodexSignInPageElsewhereIsNeverShown(_ url: String) async throws {
        let (h, recorder) = try Self.harness(codex: Self.script(url: url, success: nil))
        defer { h.cleanup() }
        let client = await h.subscribe()
        _ = await h.engine.handle(.beginLogin(agent: .codex))
        #expect(await client.waitForMessage(Self.failed(.codex, HostEngine.codexLoginForeignReason)))
        #expect(!client.messages.contains { if case .loginPrompt = $0 { true } else { false } })
        #expect((recorder.transport?.stopCalls ?? 0) > 0)
        #expect(HostEngine.isCodexLoginPage(Self.authURL))
        #expect(!HostEngine.isCodexLoginPage("http://auth.openai.com/x"))
        #expect(!HostEngine.isCodexLoginPage("not a url %"))
        // CodexLogin already refuses a page with a user in it; this check would too.
        #expect(!HostEngine.isCodexLoginPage("https://user@auth.openai.com/x"))
        #expect(!HostEngine.isCodexLoginPage("https://user:pw@auth.openai.com/x"))
    }

    @Test func aCodexSignInIsCancelledOnceAndSaysSoOnce() async throws {
        let (h, recorder) = try Self.harness(codex: Self.script(success: nil))
        defer { h.cleanup() }
        let client = await h.subscribe()
        _ = await h.engine.handle(.beginLogin(agent: .codex))
        #expect(await h.engine.handle(.cancelLogin(agent: .codex)).isEmpty)
        #expect(await client.waitForMessage(Self.failed(.codex, HostEngine.loginCancelledReason)))
        #expect(await eventually { recorder.transports.first?.stopCalls ?? 0 > 0 })
        // A second cancel has nothing to end and says nothing.
        #expect(await h.engine.handle(.cancelLogin(agent: .codex)).isEmpty)
        try await Task.sleep(for: .milliseconds(50))
        #expect(client.messages.filter { if case .loginFailed = $0 { true } else { false } }.count == 1)

        #expect(!client.messages.contains(.loginCompleted(agent: .codex)))
    }

    /// A sign-in begun while another is still starting replaces it: the first is stopped and
    /// says nothing; cancelling the second while it starts says so once.
    @Test func aCodexSignInStartingIsReplacedQuietly() async throws {
        let (h, recorder) = try Self.harness(codex: Self.asking)
        defer { h.cleanup() }
        let client = await h.subscribe()
        let first = Task { await h.engine.handle(.beginLogin(agent: .codex)) }
        #expect(await eventually { recorder.transports.first?.written.count == 3 })
        let second = Task { await h.engine.handle(.beginLogin(agent: .codex)) }
        #expect(await first.value.isEmpty)
        #expect(recorder.transports[0].stopCalls > 0)
        #expect(await eventually { recorder.transports.count == 2 && recorder.transports[1].written.count == 3 })
        _ = await h.engine.handle(.cancelLogin(agent: .codex))
        #expect(await second.value.isEmpty)
        #expect(recorder.transports[1].stopCalls > 0)
        #expect(await client.waitForMessage(Self.failed(.codex, HostEngine.loginCancelledReason)))
        try await Task.sleep(for: .milliseconds(50))
        #expect(client.messages.filter { if case .loginFailed = $0 { true } else { false } }
            == [.loginFailed(agent: .codex, reason: HostEngine.loginCancelledReason)])
        #expect(!client.messages.contains { if case .loginPrompt = $0 { true } else { false } })
    }

    // MARK: Claude

    static let status = [Fake.claude, "auth", "status", "--json"]

    /// The Studio opens Claude's sign-in in its terminal window on the sessions' tmux server
    /// and names it; the sign-in ends when Claude's own probe turns signed-in.
    @Test func claudeSignsInInItsTerminalAndCompletesWhenTheProbeTurnsTrue() async throws {
        let (h, _) = try Self.harness()
        defer { h.cleanup() }
        h.tmux.tracksWindows()
        h.cli.answer(Self.status, Self.signedOut)
        let client = await h.subscribe()
        #expect(await h.engine.handle(.openSignInTerminal(agent: .claude))
            == [.signInTerminal(agent: .claude, window: "login-claude")])
        let asked = h.cli.calls.count
        let start = try #require(h.tmux.calls.first { $0.first == "new-session" })
        #expect(start.contains("login-claude"))
        #expect(Array(start.suffix(3)) == [Fake.claude, "auth", "login"])
        #expect(!start.contains("--console"))
        try await Task.sleep(for: .milliseconds(30))
        #expect(!client.messages.contains(.loginCompleted(agent: .claude)))
        h.cli.answer(Self.status, Self.signedIn)
        #expect(await client.waitForMessage { $0 == .loginCompleted(agent: .claude) })
        #expect(await eventually { h.tmux.calls.contains(["kill-session", "-t", "=login-claude"]) })
        // While it waited, only Claude's sign-in was asked: no other probe of either agent.
        let waiting = h.cli.calls.dropFirst(asked)
        #expect(!waiting.isEmpty)
        #expect(waiting.allSatisfy { $0 == Self.status })
        Self.expectNoPaneUse(h)
    }

    @Test func claudesWindowExitingEndsTheSignIn() async throws {
        let (h, _) = try Self.harness()
        defer { h.cleanup() }
        let client = await h.subscribe()
        // Signed out when the window's command exits: the sign-in failed. (An older client's
        // `beginLogin` opens the same window, unnamed.)
        h.cli.answer(Self.status, Self.signedOut)
        #expect(await h.engine.handle(.beginLogin(agent: .claude)).isEmpty)
        #expect(await client.waitForMessage(Self.failed(.claude, HostEngine.loginEndedSignedOutReason)))
        // Signed in already, and in again when it exits: done, though the probe never changed.
        h.cli.answer(Self.status, Self.signedIn)
        h.tmux.setLive(["login-claude"])
        _ = await h.engine.handle(.listAgents)
        _ = await h.engine.handle(.openSignInTerminal(agent: .claude))
        try await Task.sleep(for: .milliseconds(30))
        #expect(!client.messages.contains(.loginCompleted(agent: .claude)))
        h.tmux.setLive([])
        #expect(await client.waitForMessage { $0 == .loginCompleted(agent: .claude) })
        Self.expectNoPaneUse(h)
    }

    @Test func claudesSignInTimesOutOrCannotStart() async throws {
        let (h, _) = try Self.harness(timing: Self.timing(polls: 12))
        defer { h.cleanup() }
        h.tmux.tracksWindows()
        h.cli.answer(Self.status, Self.signedOut)
        let client = await h.subscribe()
        _ = await h.engine.handle(.openSignInTerminal(agent: .claude))
        // tmux cannot say whether the window is there: the probe still runs, and time runs out.
        h.tmux.failing("list-sessions")
        #expect(await client.waitForMessage(Self.failed(.claude, HostEngine.loginTimedOutReason)))
        #expect(await h.engine.handle(.openSignInTerminal(agent: .claude)).isEmpty)
        #expect(await client.waitForMessage(Self.failed(.claude, HostEngine.claudeTerminalFailedReason)))
    }

    @Test func cancellingClaudesSignInClosesItsWindow() async throws {
        let (h, _) = try Self.harness()
        defer { h.cleanup() }
        h.tmux.tracksWindows()
        h.cli.answer(Self.status, Self.signedOut)
        let client = await h.subscribe()
        _ = await h.engine.handle(.openSignInTerminal(agent: .claude))
        #expect(await h.engine.handle(.cancelLogin(agent: .claude)).isEmpty)
        #expect(h.tmux.calls.contains(["kill-session", "-t", "=login-claude"]))
        #expect(await client.waitForMessage(Self.failed(.claude, HostEngine.loginCancelledReason)))
        // The watcher of the cancelled sign-in stops without a word, even once signed in.
        h.cli.answer(Self.status, Self.signedIn)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!client.messages.contains(.loginCompleted(agent: .claude)))
        Self.expectNoPaneUse(h)
    }

    // MARK: Requests

    @Test func noCodeIsEverTypedAndOnlyInstalledAgentsSignIn() async throws {
        let (h, _) = try Self.harness()
        defer { h.cleanup() }
        for agent in [AgentKind.claude, .codex] {
            // The old engine's message: still read, refused as not available (no code is typed).
            #expect(await h.engine.handle(.submitLoginCode(agent: agent, code: "Abc123_-#state")) == [.error("not available")])
        }
        #expect(await h.engine.handle(.beginLogin(agent: .unknown)) == [.error("unknown agent")])
        #expect(await h.engine.handle(.openSignInTerminal(agent: .codex)) == [.error(HostEngine.noTerminalSignIn)])
        try await withLifecycle(codexInstalled: false) { other in
            #expect(await other.engine.handle(.beginLogin(agent: .codex)) == [.error("codex is not installed")])
        }
        #expect(h.tmux.calls.isEmpty)
    }

    /// A laptop opens Claude's sign-in terminal only with a fresh presence proof, by either
    /// message; the Studio itself needs none.
    @Test func aRemoteClaudeSignInNeedsPresence() async throws {
        let (h, _) = try Self.harness()
        defer { h.cleanup() }
        h.tmux.tracksWindows()
        h.cli.answer(Self.status, Self.signedOut)
        let key = LaptopKey()
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: key.raw))
        let missing = [ServerMessage.error(PresenceGate.Refusal.missing.message)]
        #expect(await h.engine.handle(.openSignInTerminal(agent: .claude), client: laptop) == missing)
        #expect(await h.engine.handle(.beginLogin(agent: .claude), client: laptop) == missing)
        // A proof for something else does not fit.
        let other = try key.proof(.openInTerminal(sessionId: "s-1", interrupt: false), at: h.clock.now)
        #expect(await h.engine.handle(.openSignInTerminal(agent: .claude, proof: other), client: laptop)
            == [.error(PresenceGate.Refusal.invalid.message)])
        #expect(!h.tmux.calls.contains { $0.first == "new-session" })
        // Proven, it opens; each proof once.
        let proof = try key.proof(.signIn(agent: .claude), at: h.clock.now)
        #expect(await h.engine.handle(.openSignInTerminal(agent: .claude, proof: proof), client: laptop)
            == [.signInTerminal(agent: .claude, window: "login-claude")])
        let again = try key.proof(.signIn(agent: .claude), at: h.clock.now.addingTimeInterval(1))
        #expect(await h.engine.handle(.beginLogin(agent: .claude, proof: again), client: laptop) == [])
        // The Studio's own window needs none.
        #expect(await h.engine.handle(.openSignInTerminal(agent: .claude), client: ClientOutbox())
            == [.signInTerminal(agent: .claude, window: "login-claude")])
        #expect(PresenceStatement.signIn(agent: .claude).message(signedAt: Date(timeIntervalSince1970: 5))
            == Data("mc-presence-1|sign-in|claude|5".utf8))
        _ = await h.engine.handle(.cancelLogin(agent: .claude))
    }

    /// Z0 I-4: Codex's sign-in replaces the Studio's account too, so a laptop needs a proof
    /// bound to the agent; a copied SSH key cannot sign the Studio in as someone else.
    @Test func aRemoteCodexSignInNeedsPresence() async throws {
        let (h, recorder) = try Self.harness(codex: Self.script(success: nil))
        defer { h.cleanup() }
        let key = LaptopKey()
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: key.raw))
        #expect(await h.engine.handle(.beginLogin(agent: .codex), client: laptop) == [.error(PresenceGate.Refusal.missing.message)])
        let claudes = try key.proof(.signIn(agent: .claude), at: h.clock.now)
        #expect(await h.engine.handle(.beginLogin(agent: .codex, proof: claudes), client: laptop)
            == [.error(PresenceGate.Refusal.invalid.message)])
        #expect(recorder.transportSpecs.isEmpty)
        let client = await h.subscribe()
        let proof = try key.proof(.signIn(agent: .codex), at: h.clock.now)
        #expect(await h.engine.handle(.beginLogin(agent: .codex, proof: proof), client: laptop) == [])
        #expect(await client.waitForMessage { if case .loginPrompt = $0 { true } else { false } })
        _ = await h.engine.handle(.cancelLogin(agent: .codex))
        #expect(PresenceStatement.signIn(agent: .codex).message(signedAt: Date(timeIntervalSince1970: 5))
            == Data("mc-presence-1|sign-in|codex|5".utf8))
    }

    /// Without Claude on the Studio there is no window to open.
    @Test func noClaudeNoTerminal() async throws {
        let missing = try LifecycleHarness(claudeInstalled: false)
        defer { missing.cleanup() }
        #expect(await missing.engine.handle(.openSignInTerminal(agent: .claude)) == [.error("claude is not installed")])
        #expect(missing.tmux.calls.isEmpty)
    }

    /// Claude's sign-in probe alone: nothing before Claude was found, nothing recorded when
    /// it does not answer, and its answer recorded otherwise.
    @Test func claudesAuthIsProbedAlone() async throws {
        let cli = CLIRunner()
        let inventory = AgentInventory(
            runner: cli, environment: .init(home: "/h", isExecutable: { $0 == Fake.claude }), configured: [.claude: Fake.claude])
        #expect(await inventory.refreshClaudeAuth() == nil)
        #expect(cli.calls.isEmpty)
        cli.answer([Fake.claude, "--version"], .ok("2.1.332 (Claude Code)\n"))
        cli.answer([Fake.claude, "auth", "status", "--json"], Self.signedOut)
        await inventory.refresh()
        cli.fail([Fake.claude, "auth", "status", "--json"])
        #expect(await inventory.refreshClaudeAuth() == nil)
        #expect(await inventory.probe(.claude)?.loggedIn == false)
        #expect(cli.calls.last == [Fake.claude, "auth", "status", "--json"])
    }

    @Test func theCoordinatorEndsNothingTwice() async throws {
        let coordinator = LoginCoordinator()
        await coordinator.cancel(.claude)
        await coordinator.cancel(.codex)
        await coordinator.setClaudeActive()
        #expect(await coordinator.isActive(.claude))
        await coordinator.cancel(.claude)
        #expect(await !coordinator.isActive(.claude))
        #expect(await !coordinator.isActive(.codex))
        #expect(LoginCoordinator.windowName(.codex) == "login-codex")
        // A token that is no longer the current one releases nothing.
        let first = await coordinator.keep(codex: NoTransport())
        let second = await coordinator.keep(codex: NoTransport())
        await coordinator.release(codex: first)
        #expect(await coordinator.isActive(.codex))
        await coordinator.release(codex: second)
        #expect(await !coordinator.isActive(.codex))
    }
}

import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// I5 (spec §6.7, §9.3, R14): Codex signs in through `account/login/start` on a short-lived
/// app-server; Claude through `claude auth login` in a window the host never types into or
/// reads.
@Suite(.timeLimit(.minutes(2))) struct LoginDriveTests {
    static let authURL = "https://auth.example/oauth/authorize?state=abc"
    static let loginId = "00000000-0000-4000-8000-0000000000a1"
    static let fixture = AgentScript.fixture("codex/login").steps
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
        return (try LifecycleHarness(timing: timing, runtime: runtime), recorder)
    }

    static func failed(_ agent: AgentKind, _ reason: String) -> @Sendable (ServerMessage) -> Bool {
        { $0 == .loginFailed(agent: agent, reason: reason) }
    }

    /// Nothing ever looks at or types into a pane.
    static func expectNoPaneUse(_ h: LifecycleHarness) {
        let verbs = Set((h.loginTmux.calls + h.tmux.calls).compactMap(\.first))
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
        #expect(spec.environment["OPENAI_API_KEY"] == nil)
        #expect(spec.environment["HOME"]?.hasSuffix("/agent-home") == true)
        #expect(recorder.transport?.written.compactMap { $0["method"]?.stringValue }
            == ["initialize", "initialized", "account/login/start"])
        // No window for Codex, and nothing left running.
        #expect(h.loginTmux.calls.isEmpty)
        #expect(await eventually { await !(h.engine.lifecycle?.login.isActive(.codex) ?? true) })
        #expect(await h.engine.lifecycle?.inventory.probe(.codex)?.loggedIn == true)
    }

    @Test func aCodexSignInThatFailsOrCannotStartSaysSo() async throws {
        let failing = Array(Self.fixture.dropLast()) + [
            CodexStep.note("account/login/completed", ["loginId": .string(Self.loginId), "success": false]),
        ]
        let (h, _) = try Self.harness(codex: failing)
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

    @Test func aCodexSignInIsCancelledOrReplaced() async throws {
        let (h, recorder) = try Self.harness(codex: Array(Self.fixture.dropLast()))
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
        let (h, recorder) = try Self.harness(codex: Array(Self.fixture.dropLast(2)))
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

    @Test func claudeSignsInInItsWindowAndCompletesWhenTheProbeTurnsTrue() async throws {
        let (h, _) = try Self.harness()
        defer { h.cleanup() }
        h.cli.answer([Fake.claude, "auth", "status", "--json"], Self.signedOut)
        h.loginTmux.setLive(["login-claude"])
        let client = await h.subscribe()
        #expect(await h.engine.handle(.beginLogin(agent: .claude)).isEmpty)
        let start = try #require(h.loginTmux.calls.first { $0.first == "new-session" })
        #expect(start.contains("login-claude"))
        #expect(Array(start.suffix(3)) == [Fake.claude, "auth", "login"])
        #expect(!start.contains("--console"))
        try await Task.sleep(for: .milliseconds(30))
        #expect(!client.messages.contains(.loginCompleted(agent: .claude)))
        h.cli.answer([Fake.claude, "auth", "status", "--json"], Self.signedIn)
        #expect(await client.waitForMessage { $0 == .loginCompleted(agent: .claude) })
        #expect(await eventually { h.loginTmux.calls.last == ["kill-session", "-t", "=login-claude"] })
        Self.expectNoPaneUse(h)
    }

    @Test func claudesWindowExitingEndsTheSignIn() async throws {
        let (h, _) = try Self.harness()
        defer { h.cleanup() }
        let client = await h.subscribe()
        // Signed out when the window's command exits: the sign-in failed.
        h.cli.answer([Fake.claude, "auth", "status", "--json"], Self.signedOut)
        _ = await h.engine.handle(.beginLogin(agent: .claude))
        #expect(await client.waitForMessage(Self.failed(.claude, HostEngine.loginEndedSignedOutReason)))
        // Signed in already, and in again when it exits: done, though the probe never changed.
        h.cli.answer([Fake.claude, "auth", "status", "--json"], Self.signedIn)
        h.loginTmux.setLive(["login-claude"])
        _ = await h.engine.handle(.listAgents)
        _ = await h.engine.handle(.beginLogin(agent: .claude))
        try await Task.sleep(for: .milliseconds(30))
        #expect(!client.messages.contains(.loginCompleted(agent: .claude)))
        h.loginTmux.setLive([])
        #expect(await client.waitForMessage { $0 == .loginCompleted(agent: .claude) })
        Self.expectNoPaneUse(h)
    }

    @Test func claudesSignInTimesOutOrCannotStart() async throws {
        let (h, _) = try Self.harness(timing: Self.timing(polls: 12))
        defer { h.cleanup() }
        h.cli.answer([Fake.claude, "auth", "status", "--json"], Self.signedOut)
        // tmux cannot say whether the window is there: the probe still runs, and time runs out.
        h.loginTmux.failing("list-sessions")
        let client = await h.subscribe()
        _ = await h.engine.handle(.beginLogin(agent: .claude))
        #expect(await client.waitForMessage(Self.failed(.claude, HostEngine.loginTimedOutReason)))
        h.loginTmux.failing("new-session")
        _ = await h.engine.handle(.beginLogin(agent: .claude))
        #expect(await client.waitForMessage(Self.failed(.claude, "could not start the sign-in")))
    }

    @Test func cancellingClaudesSignInKillsItsWindow() async throws {
        let (h, _) = try Self.harness()
        defer { h.cleanup() }
        h.cli.answer([Fake.claude, "auth", "status", "--json"], Self.signedOut)
        h.loginTmux.setLive(["login-claude"])
        let client = await h.subscribe()
        _ = await h.engine.handle(.beginLogin(agent: .claude))
        #expect(await h.engine.handle(.cancelLogin(agent: .claude)).isEmpty)
        #expect(h.loginTmux.calls.last == ["kill-session", "-t", "=login-claude"])
        #expect(await client.waitForMessage(Self.failed(.claude, HostEngine.loginCancelledReason)))
        // The watcher of the cancelled sign-in stops without a word, even once signed in.
        h.cli.answer([Fake.claude, "auth", "status", "--json"], Self.signedIn)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!client.messages.contains(.loginCompleted(agent: .claude)))
        Self.expectNoPaneUse(h)
    }

    // MARK: Requests

    @Test func noCodeIsEverTypedAndOnlyInstalledAgentsSignIn() async throws {
        let (h, _) = try Self.harness()
        defer { h.cleanup() }
        for agent in [AgentKind.claude, .codex] {
            #expect(await h.engine.handle(.submitLoginCode(agent: agent, code: "Abc123_-#state")) == [.error("this agent takes no code")])
        }
        #expect(await h.engine.handle(.beginLogin(agent: .unknown)) == [.error("unknown agent")])
        try await withLifecycle(codexInstalled: false) { other in
            #expect(await other.engine.handle(.beginLogin(agent: .codex)) == [.error("codex is not installed")])
        }
        #expect(h.loginTmux.calls.isEmpty)
    }

    @Test func theCoordinatorEndsNothingTwice() async throws {
        let tmux = FakeTmux()
        let coordinator = LoginCoordinator(tmux: TmuxController(runner: tmux, tmux: URL(fileURLWithPath: "/t")))
        await coordinator.cancel(.claude)
        await coordinator.cancel(.codex)
        #expect(tmux.calls.isEmpty)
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

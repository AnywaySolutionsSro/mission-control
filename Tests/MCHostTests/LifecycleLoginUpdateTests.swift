import Foundation
import MCProtocol
import Testing
@testable import MCHost

private extension StreamRecorder {
    func lifecycle(of id: String) -> SessionLifecycleState? {
        messages.reversed().lazy.compactMap { message -> SessionLifecycleState? in
            if case .sessionLifecycle(let state) = message, state.sessionId == id { return state }
            return nil
        }.first
    }

    func loggedIn(_ agent: AgentKind) -> Bool? {
        messages.reversed().lazy.compactMap { message -> [AgentStatus]? in
            if case .agentInventory(let statuses) = message { return statuses }
            return nil
        }.first?.first { $0.agent == agent }?.loggedIn
    }
}

private let claudeLink = "https://claude.ai/oauth/authorize?code=true"
private let slowLogin = LifecycleTiming(
    inventoryInterval: 60, exitPoll: .milliseconds(1), exitPolls: 3, loginPoll: .milliseconds(2), loginPolls: 2_000,
    settle: .milliseconds(1))

@Suite struct LifecycleLoginTests {
    @Test func claudeSignsInWithAPastedCode() async throws {
        try await withLifecycle(timing: slowLogin) { h in
            let recorder = await h.subscribe()
            h.loginTmux.screens("login-claude", ["Opening browser to sign in…", "visit: \(claudeLink)\nPaste code here if prompted >"])
            h.loginTmux.setLive(["login-claude"])
            #expect(await h.engine.handle(.beginLogin(agent: .claude)).isEmpty)
            #expect(await recorder.waitForMessage { $0 == .loginPrompt(agent: .claude, url: claudeLink, userCode: nil, expiresAt: nil) })
            let start = try #require(h.loginTmux.calls.first { $0.first == "new-session" })
            #expect(start.contains("BROWSER=/usr/bin/true"))
            #expect(Array(start.suffix(4)) == [Fake.claude, "auth", "login", "--claudeai"])

            #expect(await h.engine.handle(.submitLoginCode(agent: .codex, code: "abcdefgh")) == [.error("this agent takes no code")])
            #expect(await h.engine.handle(.submitLoginCode(agent: .claude, code: "bad code")) == [.error("invalid code")])
            #expect(await h.engine.handle(.submitLoginCode(agent: .claude, code: "Abc123_-#state")).isEmpty)
            #expect(h.loginTmux.calls.contains(["send-keys", "-t", "=login-claude:", "-l", "--", "Abc123_-#state"]))

            h.loginTmux.screens("login-claude", ["Login successful"])
            #expect(await recorder.waitForMessage { $0 == .loginCompleted(agent: .claude) })
            #expect(await eventually { h.loginTmux.calls.last == ["kill-session", "-t", "=login-claude"] })
        }
    }

    @Test func codexSignsInWithADeviceCode() async throws {
        try await withLifecycle(timing: slowLogin) { h in
            try h.addSession(id: "c", agent: .codex)
            _ = await h.engine.handleHook(HookEnvelope(
                kind: .stopFailure, sessionId: "c", requestId: UUID(), payload: .object(["error": .string("authentication_failed")])))
            let recorder = await h.subscribe()
            #expect(recorder.lifecycle(of: "c") == nil)
            #expect(await recorder.waitForMessage { $0.isLifecycle(of: "c", needsLogin: true) })
            h.loginTmux.screens("login-codex", ["Open https://auth.openai.com/codex/device\nEnter AB12-CD345"])
            h.loginTmux.setLive(["login-codex"])
            #expect(await h.engine.handle(.beginLogin(agent: .codex)).isEmpty)
            let expires = h.clock.now.addingTimeInterval(900)
            #expect(await recorder.waitForMessage {
                $0 == .loginPrompt(agent: .codex, url: "https://auth.openai.com/codex/device", userCode: "AB12-CD345", expiresAt: expires)
            })
            // The command exits once the code is approved; the host checks the sign-in.
            h.loginTmux.setLive([])
            #expect(await recorder.waitForMessage { $0 == .loginCompleted(agent: .codex) })
            #expect(await recorder.waitForMessage { $0.isLifecycle(of: "c", needsLogin: false) })
        }
    }

    @Test func aSignInThatEndsSignedOutFails() async throws {
        try await withLifecycle { h in
            let recorder = await h.subscribe()
            h.cli.answer([h.codex, "login", "status"], .ok(status: 1))
            h.loginTmux.screens("login-codex", ["https://auth.openai.com/codex/device ZZ99-YY88"])
            _ = await h.engine.handle(.beginLogin(agent: .codex))
            #expect(await recorder.waitForMessage { $0 == .loginFailed(agent: .codex, reason: "The sign-in ended without signing in.") })
        }
    }

    @Test(arguments: [
        ("error: device code login is not enabled", "Device code sign-in is turned off in your ChatGPT security settings."),
        ("nothing useful", "the sign-in link did not appear"),
    ])
    func aSignInWithoutALinkFails(_ screen: String, _ reason: String) async throws {
        try await withLifecycle { h in
            let recorder = await h.subscribe()
            h.loginTmux.screens("login-codex", [screen])
            #expect(await h.engine.handle(.beginLogin(agent: .codex)).isEmpty)
            #expect(await recorder.waitForMessage { $0 == .loginFailed(agent: .codex, reason: reason) })
            #expect(await h.engine.handle(.cancelLogin(agent: .codex)).isEmpty)
        }
    }

    @Test(arguments: ["new-session", "capture-pane"])
    func aBrokenSignInWindowFails(_ verb: String) async throws {
        try await withLifecycle { h in
            let recorder = await h.subscribe()
            h.loginTmux.failing(verb)
            _ = await h.engine.handle(.beginLogin(agent: .claude))
            let reason = verb == "new-session" ? "could not start the sign-in" : "the sign-in link did not appear"
            #expect(await recorder.waitForMessage { $0 == .loginFailed(agent: .claude, reason: reason) })
        }
    }

    @Test func aFailureOnScreenOrATimeoutEndsTheSignIn() async throws {
        try await withLifecycle { h in
            let recorder = await h.subscribe()
            h.loginTmux.setLive(["login-claude"])
            h.loginTmux.screens("login-claude", ["visit: \(claudeLink)", "OAuth error: denied"])
            _ = await h.engine.handle(.beginLogin(agent: .claude))
            #expect(await recorder.waitForMessage { $0 == .loginFailed(agent: .claude, reason: "The sign-in failed.") })
            h.loginTmux.screens("login-claude", ["visit: \(claudeLink)"])
            _ = await h.engine.handle(.beginLogin(agent: .claude))
            h.loginTmux.failing("capture-pane")
            #expect(await recorder.waitForMessage { $0 == .loginFailed(agent: .claude, reason: "The sign-in timed out.") })
        }
    }

    @Test func aNewSignInReplacesTheOldOneAndCancelEndsIt() async throws {
        try await withLifecycle(timing: slowLogin) { h in
            let recorder = await h.subscribe()
            h.loginTmux.setLive(["login-claude"])
            h.loginTmux.screens("login-claude", ["visit: \(claudeLink)"])
            _ = await h.engine.handle(.beginLogin(agent: .claude))
            _ = await h.engine.handle(.beginLogin(agent: .claude))
            #expect(await h.engine.handle(.cancelLogin(agent: .claude)).isEmpty)
            #expect(await recorder.waitForMessage { $0 == .loginFailed(agent: .claude, reason: "Sign-in cancelled.") })
            #expect(await h.engine.handle(.submitLoginCode(agent: .claude, code: "abcdefgh")) == [.error("no sign-in in progress")])
            try await Task.sleep(for: .milliseconds(30))
            #expect(recorder.messages.filter { if case .loginFailed = $0 { true } else { false } }.count == 1)
            #expect(!recorder.messages.contains(.loginCompleted(agent: .claude)))
        }
    }

    @Test func typingTheCodeCanFail() async throws {
        try await withLifecycle(timing: slowLogin) { h in
            h.loginTmux.setLive(["login-claude"])
            h.loginTmux.screens("login-claude", ["visit: \(claudeLink)"])
            _ = await h.engine.handle(.beginLogin(agent: .claude))
            h.loginTmux.failing("send-keys")
            #expect(await h.engine.handle(.submitLoginCode(agent: .claude, code: "abcdefgh")) == [.error("could not type the code")])
            _ = await h.engine.handle(.cancelLogin(agent: .claude))
        }
    }

    @Test func onlyInstalledAgentsSignIn() async throws {
        try await withLifecycle(codexInstalled: false) { h in
            #expect(await h.engine.handle(.beginLogin(agent: .unknown)) == [.error("unknown agent")])
            #expect(await h.engine.handle(.beginLogin(agent: .codex)) == [.error("codex is not installed")])
            #expect(h.loginTmux.calls.isEmpty)
        }
    }
}

private extension ServerMessage {
    func isLifecycle(of id: String, needsLogin: Bool) -> Bool {
        if case .sessionLifecycle(let state) = self { return state.sessionId == id && state.needsLogin == needsLogin }
        return false
    }
}

@Suite struct LifecycleDetectionTests {
    @Test func otherStopFailuresAreNotSignIns() async throws {
        try await withLifecycle { h in
            try h.addSession()
            let recorder = await h.subscribe()
            for payload: JSONValue in [.object(["error": .string("rate_limit")]), .object([:])] {
                _ = await h.engine.handleHook(HookEnvelope(kind: .stopFailure, sessionId: Fake.claudeId, requestId: UUID(), payload: payload))
            }
            _ = await h.engine.handleHook(HookEnvelope(
                kind: .stopFailure, sessionId: "unknown", requestId: UUID(), payload: .object(["error": .string("authentication_failed")])))
            try await Task.sleep(for: .milliseconds(20))
            #expect(recorder.lifecycle(of: Fake.claudeId) == nil)
        }
    }

    @Test func pollingFlagsAndClearsSignInPerAgent() async throws {
        try await withLifecycle { h in
            try h.addSession()
            try h.addSession(id: "c", agent: .codex)
            let recorder = await h.subscribe()
            h.cli.answer([Fake.claude, "auth", "status", "--json"], .ok(#"{"loggedIn":false}"#, status: 1))
            h.tmux.screens(SessionNaming.name(project: "demo", id: "c"), ["■ Your access token could not be refreshed."])
            await h.engine.lifecycleTick()
            #expect(await recorder.waitFor { _ in recorder.lifecycle(of: Fake.claudeId)?.needsLogin == true })
            #expect(await eventually { recorder.lifecycle(of: "c")?.needsLogin == true })
            #expect(await eventually { recorder.loggedIn(.claude) == false && recorder.loggedIn(.codex) == false })
            // Within the interval nothing is probed again.
            let probes = h.cli.calls.count
            await h.engine.lifecycleTick()
            #expect(h.cli.calls.count == probes)
            // The next probe finds Claude signed in again (after another app's login).
            h.clock.advance(by: 61)
            LifecycleHarness.answerHealthy(h.cli, codex: h.codex)
            h.tmux.screens(SessionNaming.name(project: "demo", id: "c"), ["› ready"])
            await h.engine.lifecycleTick()
            #expect(await eventually { recorder.lifecycle(of: Fake.claudeId)?.needsLogin == false })
            #expect(await eventually { recorder.lifecycle(of: "c")?.needsLogin == false })
        }
    }

    @Test func aNewClientHearsTheLiveSessionsStates() async throws {
        try await withLifecycle { h in
            try h.addSession()
            try h.addSession(id: "gone")
            await h.engine.announceLifecycle(of: [Fake.claudeId, "gone"])
            try h.store.removeSession(id: "gone")
            let greeting = await h.engine.lifecycleGreeting()
            #expect(greeting.count == 1)
            #expect(greeting.first == .sessionLifecycle(SessionLifecycleState(
                sessionId: Fake.claudeId, needsLogin: false, model: nil, effort: nil, restartAvailable: false, busy: false)))
        }
    }
}

@Suite struct LifecycleUpdateTests {
    @Test func refusals() async throws {
        try await withLifecycle { h in
            #expect(await h.engine.handle(.updateAgent(agent: .unknown)) == [.error("unknown agent")])
            let recorder = await h.subscribe()
            try h.addSession(id: "c", agent: .codex, status: .working)
            #expect(await h.engine.handle(.updateAgent(agent: .codex)).isEmpty)
            #expect(await recorder.waitForMessage {
                $0 == .agentUpdate(agent: .codex, phase: .failed, message: "1 Codex session(s) are working; update once they are idle.")
            })
            #expect(h.updater.calls.isEmpty)
        }
    }

    @Test func codexNotInstalledCannotUpdate() async throws {
        try await withLifecycle(codexInstalled: false) { h in
            let recorder = await h.subscribe()
            #expect(await h.engine.handle(.updateAgent(agent: .codex)).isEmpty)
            #expect(await recorder.waitForMessage { $0 == .agentUpdate(agent: .codex, phase: .failed, message: "Codex is not installed.") })
        }
    }

    @Test func anUpdatedCodexThatDoesNotAnswerNamesNoVersion() async throws {
        let cli = SharedCLI()
        try await withLifecycle(updateRunner: ActionRunner { cli.value?.answer([cli.codex, "--version"], .ok(status: 1)) }) { h in
            cli.set(h.cli, codex: h.codex)
            let recorder = await h.subscribe()
            _ = await h.engine.handle(.updateAgent(agent: .codex))
            #expect(await recorder.waitForMessage { $0 == .agentUpdate(
                agent: .codex, phase: .succeeded, message: "Codex the new version; resumed 0 of 0 session(s).") })
        }
    }

    @Test func codexUpdatesWhenIdleAndResumesItsSessions() async throws {
        try await withLifecycle { h in
            let recorder = await h.subscribe()
            try h.addSession(id: "c", agent: .codex, launch: SessionLaunch(sessionId: "c", conversationId: Fake.codexThread, launchedVersion: "0.172.0"))
            h.updater.answer([h.codex, "update"], .ok("Update ran successfully! Please restart Codex."))
            h.cli.answer([h.codex, "--version"], .ok("codex-cli 0.173.0"))
            #expect(await h.engine.handle(.updateAgent(agent: .codex)).isEmpty)
            #expect(h.updater.calls == [[h.codex, "update"]])
            #expect(await recorder.waitForMessage { $0 == .agentUpdate(agent: .codex, phase: .started, message: nil) })
            #expect(await recorder.waitForMessage { $0 == .agentUpdate(agent: .codex, phase: .succeeded, message: "Codex 0.173.0; resumed 1 of 1 session(s).") })
            #expect(h.tmux.calls.contains { $0.first == "respawn-pane" && $0.contains("resume") })
            #expect(try h.launch("c")?.launchedVersion == "0.173.0")
        }
    }

    @Test func aFailedCodexUpdateReportsItsOutputTail() async throws {
        try await withLifecycle { h in
            let recorder = await h.subscribe()
            h.updater.answer([h.codex, "update"], .ok(status: 1, stderr: "curl: \u{1B}[31m(6) Could not resolve host"))
            _ = await h.engine.handle(.updateAgent(agent: .codex))
            #expect(await recorder.waitForMessage { $0 == .agentUpdate(agent: .codex, phase: .failed, message: "curl: (6) Could not resolve host") })
            h.updater.fail([h.codex, "update"])
            _ = await h.engine.handle(.updateAgent(agent: .codex))
            #expect(await recorder.waitForMessage { $0 == .agentUpdate(agent: .codex, phase: .failed, message: "The update did not finish.") })
        }
    }

    @Test func failureMessagesAreBounded() {
        #expect(HostEngine.updateFailure(.ok(status: 1)) == "The update failed.")
        #expect(HostEngine.updateFailure(.ok("out", status: 1)) == "out")
        #expect(HostEngine.updateFailure(.ok(String(repeating: "x", count: 5_000), status: 1)).count == HostEngine.maxUpdateMessage)
    }

    @Test func oneUpdateAtATime() async throws {
        let gate = GateRunner()
        try await withLifecycle(updateRunner: gate) { h in
            _ = await h.engine.handle(.listAgents)
            async let first = h.engine.handle(.updateAgent(agent: .codex))
            #expect(await eventually { gate.calls == 1 })
            #expect(await h.engine.handle(.updateAgent(agent: .codex)) == [.error("update already running")])
            gate.open()
            #expect(await first.isEmpty)
        }
    }

    @Test func claudeRestartsItsOutdatedIdleSessions() async throws {
        try await withLifecycle { h in
            let recorder = await h.subscribe()
            let old = SessionLaunch(sessionId: Fake.claudeId, conversationId: Fake.claudeId, launchedVersion: "2.1.300")
            let idle = try h.addSession(launch: old)
            try h.addSession(id: "busy", status: .working, launch: SessionLaunch(sessionId: "busy", launchedVersion: "2.1.300"))
            try h.addSession(id: "current", launch: SessionLaunch(sessionId: "current", launchedVersion: "2.1.332"))
            #expect(await h.engine.handle(.updateAgent(agent: .claude)).isEmpty)
            #expect(h.tmux.calls == [
                ["send-keys", "-t", "=\(idle.name):", "-l", "--", "/restart"], ["send-keys", "-t", "=\(idle.name):", "Enter"],
            ])
            #expect(await recorder.waitForMessage { $0 == .agentUpdate(
                agent: .claude, phase: .succeeded,
                message: "Restarted 1 session(s) on 2.1.332; 1 working session(s) can restart once idle.") })
            try h.store.removeSession(id: "busy")
            _ = await h.engine.handle(.updateAgent(agent: .claude))
            #expect(await recorder.waitForMessage { $0 == .agentUpdate(agent: .claude, phase: .succeeded, message: "Restarted 0 session(s) on 2.1.332.") })
        }
    }

    @Test func aClaudeThatIsNotThereNamesNoVersion() async throws {
        try await withLifecycle { h in
            let recorder = await h.subscribe()
            h.cli.answer([Fake.claude, "--version"], .ok(status: 1))
            _ = await h.engine.handle(.updateAgent(agent: .claude))
            #expect(await recorder.waitForMessage { $0 == .agentUpdate(
                agent: .claude, phase: .succeeded, message: "Restarted 0 session(s) on the installed version.") })
        }
    }
}

/// Hands a harness's CLI fake to a runner created before the harness.
private final class SharedCLI: @unchecked Sendable {
    private let lock = NSLock()
    private var runner: CLIRunner?
    private var path = ""

    var value: CLIRunner? { lock.withLock { runner } }
    var codex: String { lock.withLock { path } }

    func set(_ runner: CLIRunner, codex: String) {
        lock.withLock {
            self.runner = runner
            path = codex
        }
    }
}

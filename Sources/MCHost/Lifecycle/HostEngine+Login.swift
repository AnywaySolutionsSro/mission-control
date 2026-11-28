import Foundation
import MCProtocol

/// Signing an agent in from anywhere (research lifecycle.md §7.2): one sign-in for the
/// whole host, run in a hidden window, its link (and Codex's code) sent to every client,
/// the code the user pastes back typed into it. Running sessions of the same account pick
/// the new sign-in up themselves.
extension HostEngine {
    func beginLogin(_ agent: AgentKind, _ lifecycle: AgentLifecycle) async -> [ServerMessage] {
        guard agent == .claude || agent == .codex else { return [.error("unknown agent")] }
        guard let executable = await executablePath(agent, lifecycle) else {
            return [.error("\(agent.rawValue) is not installed")]
        }
        // A watcher of an earlier sign-in of this agent stops at its next look.
        let generation = nextLoginGeneration(agent)
        var env = ["BROWSER": "/usr/bin/true"]
        env["PATH"] = await sessionPath()
        let request: LoginRequest
        do {
            request = try await lifecycle.login.begin(
                agent: agent, command: LoginScreen.command(agent: agent, executable: executable),
                cwd: URL(fileURLWithPath: lifecycle.home), env: env)
        } catch {
            broadcast(.loginFailed(agent: agent, reason: error.message))
            return []
        }
        let expires = agent == .codex ? clock().addingTimeInterval(LoginScreen.deviceCodeLifetime) : nil
        broadcast(.loginPrompt(agent: agent, url: request.url, userCode: request.userCode, expiresAt: expires))
        Task { await self.followLogin(agent, generation: generation, lifecycle) }
        return []
    }

    func submitLoginCode(_ agent: AgentKind, code: String, _ lifecycle: AgentLifecycle) async -> [ServerMessage] {
        guard agent == .claude else { return [.error("this agent takes no code")] }
        guard LoginScreen.isValidCode(code) else { return [.error("invalid code")] }
        do {
            try await lifecycle.login.submit(agent: agent, code: code)
            return []
        } catch {
            return [.error(error.message)]
        }
    }

    func cancelLogin(_ agent: AgentKind, _ lifecycle: AgentLifecycle) async -> [ServerMessage] {
        _ = nextLoginGeneration(agent)
        guard await lifecycle.login.isActive(agent) else { return [] }
        await lifecycle.login.cancel(agent)
        broadcast(.loginFailed(agent: agent, reason: "Sign-in cancelled."))
        return []
    }

    private func nextLoginGeneration(_ agent: AgentKind) -> Int {
        let next = (lifecycleRuntime.loginGenerations[agent] ?? 0) + 1
        lifecycleRuntime.loginGenerations[agent] = next
        return next
    }

    /// The probed executable, probing once if the inventory has not run yet.
    func executablePath(_ agent: AgentKind, _ lifecycle: AgentLifecycle) async -> String? {
        if let path = await lifecycle.inventory.probe(agent)?.path { return path }
        await refreshInventory(lifecycle)
        return await lifecycle.inventory.probe(agent)?.path
    }

    /// Watches the sign-in window until it succeeds, fails, exits or runs out of time;
    /// stops quietly once a newer sign-in (or a cancel) has replaced it.
    private func followLogin(_ agent: AgentKind, generation: Int, _ lifecycle: AgentLifecycle) async {
        let polls = lifecycle.timing.loginPolls
        var poll = 0
        var outcome = LoginScreen.Outcome.waiting
        while outcome == .waiting {
            try? await lifecycle.sleep(lifecycle.timing.loginPoll)
            outcome = poll < polls ? await loginOutcome(agent, lifecycle) : .failed("The sign-in timed out.")
            guard lifecycleRuntime.loginGenerations[agent] == generation else { return }
            poll += 1
        }
        if case .failed(let reason) = outcome {
            await finishLogin(agent, failure: reason, lifecycle)
        } else {
            await finishLogin(agent, failure: nil, lifecycle)
        }
    }

    /// The window's outcome; once the command has exited, whether the agent is signed in.
    private func loginOutcome(_ agent: AgentKind, _ lifecycle: AgentLifecycle) async -> LoginScreen.Outcome {
        if let outcome = await lifecycle.login.state(agent) { return outcome }
        await refreshInventory(lifecycle)
        let signedIn = await lifecycle.inventory.probe(agent)?.loggedIn == true
        return signedIn ? .succeeded : .failed("The sign-in ended without signing in.")
    }

    private func finishLogin(_ agent: AgentKind, failure: String?, _ lifecycle: AgentLifecycle) async {
        _ = nextLoginGeneration(agent)
        await lifecycle.login.cancel(agent)
        if let failure {
            broadcast(.loginFailed(agent: agent, reason: failure))
            return
        }
        log("host: \(agent.rawValue) is signed in again")
        await lifecycle.inventory.setLoggedIn(agent, true)
        clearSignIn(of: agent)
        broadcast(.loginCompleted(agent: agent))
        await announceInventory(lifecycle)
    }
}

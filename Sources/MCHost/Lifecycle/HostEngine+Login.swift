import Foundation
import MCProtocol

/// Signing an agent in from anywhere (spec §6.7, §9.3, R14): one sign-in per agent for the
/// whole host, on its subscription. Nothing is typed into a window and no screen is read.
///
/// - Codex: `account/login/start` on a short-lived `codex app-server` (`CodexLogin`). Its
///   address, only on `codexLoginHosts`, goes to every client (`loginPrompt`);
///   `account/login/completed` ends it.
/// - Claude: `claude auth login` in the terminal window `login-claude` on the sessions' tmux
///   server (`openSignInTerminal(_:)`), which the client shows and the user signs in in. It
///   ends when `claude auth status` turns signed-in, or when the window's command exits.
///
/// Running sessions of the same account pick the new sign-in up themselves.
extension HostEngine {
    /// While the window is open, Claude's sign-in is probed every this many looks.
    static let claudeLoginProbeEvery = 5
    static let loginCancelledReason = "Sign-in cancelled."
    static let loginTimedOutReason = "The sign-in timed out."
    static let loginEndedSignedOutReason = "The sign-in ended without signing in."
    static let codexLoginFailedReason = "The sign-in did not complete."
    static let codexLoginNotStartedReason = "The sign-in could not start."
    static let claudeTerminalFailedReason = "The sign-in terminal could not be opened on the Studio."
    static let noTerminalSignIn = "this agent signs in without a terminal"
    static let codexLoginForeignReason = "Codex gave a sign-in page that is not OpenAI's, so it was not shown."
    /// Where Codex's ChatGPT sign-in page may be (`account/login/start`'s `authUrl`).
    static let codexLoginHosts: Set<String> = ["auth.openai.com"]

    /// An `https` page on `codexLoginHosts`, with no user, password or port.
    static func isCodexLoginPage(_ url: String) -> Bool {
        guard let parts = URLComponents(string: url), parts.scheme == "https", parts.user == nil, parts.password == nil,
              parts.port == nil, let host = parts.host?.lowercased()
        else { return false }
        return codexLoginHosts.contains(host)
    }

    /// A sign-in replaces the account every session of the agent runs under: Claude's opens
    /// a terminal on the Studio, and Codex's page signs in whoever opens it. From a laptop
    /// either needs a presence proof (`PresenceStatement.signIn`), whichever message asks
    /// for it. Nil when allowed.
    func refuseSignIn(_ agent: AgentKind, proof: PresenceProof?, client: ClientOutbox?) -> [ServerMessage]? {
        refusePresence(.signIn(agent: agent), proof: proof, client: client, doing: "open the \(agent.rawValue) sign-in")
    }

    /// An update replaces the program every session of the agent runs (Codex), or restarts
    /// its idle sessions (Claude): from a laptop it needs a presence proof
    /// (`PresenceStatement.updateAgent`), bound to the version facts it carries. Nil when allowed.
    func refuseUpdate(_ agent: AgentKind, facts: String?, proof: PresenceProof?, client: ClientOutbox?) -> [ServerMessage]? {
        refusePresence(.updateAgent(agent: agent, facts: facts), proof: proof, client: client, doing: "update \(agent.rawValue)")
    }

    private func refusePresence(
        _ statement: PresenceStatement, proof: PresenceProof?, client: ClientOutbox?, doing what: String
    ) -> [ServerMessage]? {
        guard let refusal = presence.check(proof, for: statement, from: client?.presence ?? .local, now: clock()) else {
            return nil
        }
        log("host: refused to \(what) for a remote client: \(refusal)")
        return [.error(refusal.message)]
    }

    func beginLogin(_ agent: AgentKind, _ lifecycle: AgentLifecycle) async -> [ServerMessage] {
        guard agent == .claude || agent == .codex else { return [.error("unknown agent")] }
        guard let executable = await executablePath(agent, lifecycle) else {
            return [.error("\(agent.rawValue) is not installed")]
        }
        // A watcher of an earlier sign-in of this agent stops at its next look.
        let generation = nextLoginGeneration(agent)
        if agent == .codex {
            await beginCodexLogin(executable, generation: generation, lifecycle)
        } else {
            await beginClaudeLogin(generation: generation, lifecycle)
        }
        return []
    }

    /// Nothing is typed into a sign-in: Claude's code goes into its terminal window, and
    /// Codex takes none.
    func submitLoginCode(_ agent: AgentKind, code: String, _ lifecycle: AgentLifecycle) async -> [ServerMessage] {
        [.error("this agent takes no code")]
    }

    func cancelLogin(_ agent: AgentKind, _ lifecycle: AgentLifecycle) async -> [ServerMessage] {
        _ = nextLoginGeneration(agent)
        guard await lifecycle.login.isActive(agent) else { return [] }
        await endLogin(agent, lifecycle)
        broadcast(.loginFailed(agent: agent, reason: Self.loginCancelledReason))
        return []
    }

    /// Stops what runs the agent's sign-in: Codex's app-server, Claude's terminal window.
    private func endLogin(_ agent: AgentKind, _ lifecycle: AgentLifecycle) async {
        await lifecycle.login.cancel(agent)
        if agent == .claude { await closeSignInTerminal(.claude) }
    }

    private func nextLoginGeneration(_ agent: AgentKind) -> Int {
        let next = (lifecycleRuntime.loginGenerations[agent] ?? 0) + 1
        lifecycleRuntime.loginGenerations[agent] = next
        return next
    }

    private func isCurrentLogin(_ agent: AgentKind, _ generation: Int) -> Bool {
        lifecycleRuntime.loginGenerations[agent] == generation
    }

    /// The probed executable, probing once if the inventory has not run yet.
    func executablePath(_ agent: AgentKind, _ lifecycle: AgentLifecycle) async -> String? {
        if let path = await lifecycle.inventory.probe(agent)?.path { return path }
        await refreshInventory(lifecycle)
        return await lifecycle.inventory.probe(agent)?.path
    }

    // MARK: Codex

    private func beginCodexLogin(_ executable: String, generation: Int, _ lifecycle: AgentLifecycle) async {
        let spec = TransportSpec(
            executable: URL(fileURLWithPath: executable), arguments: CodexLaunch.arguments,
            environment: await codexLoginEnvironment(), workingDirectory: URL(fileURLWithPath: lifecycle.home))
        let transport = runtime.makeTransport(spec)
        let token = await lifecycle.login.keep(codex: transport)
        let login = try? await CodexLogin.start(transport: transport, clock: runtime.clock, log: log)
        guard isCurrentLogin(.codex, generation) else {
            // A newer sign-in or a cancel replaced this one while it started, and has said so.
            await lifecycle.login.release(codex: token)
            _ = await transport.stop(grace: .zero)
            return
        }
        guard let login else {
            await finishLogin(.codex, generation: generation, failure: Self.codexLoginNotStartedReason, lifecycle)
            return
        }
        guard Self.isCodexLoginPage(login.url) else {
            // Its process is stopped with the sign-in.
            await finishLogin(.codex, generation: generation, failure: Self.codexLoginForeignReason, lifecycle)
            return
        }
        // Its callback port may be forwarded from a laptop until the sign-in ends (`loginCallbacks`).
        if let callback = SignInLinks.callback(of: login.url) {
            await lifecycle.login.setCallback(callback.port, codex: token)
        }
        let lifetime = TimeInterval(CodexLogin.defaultLoginTimeout.components.seconds)
        broadcast(.loginPrompt(agent: .codex, url: login.url, userCode: nil, expiresAt: clock().addingTimeInterval(lifetime)))
        Task { await self.followCodexLogin(login.completed, token: token, generation: generation, lifecycle) }
    }

    private func followCodexLogin(
        _ completed: @Sendable () async -> Bool, token: Int, generation: Int, _ lifecycle: AgentLifecycle
    ) async {
        let succeeded = await completed()
        await lifecycle.login.release(codex: token)
        await finishLogin(.codex, generation: generation, failure: succeeded ? nil : Self.codexLoginFailedReason, lifecycle)
    }

    /// The sessions' environment (API keys scrubbed, the login shell's `PATH`), without
    /// what `CodexLaunch` keeps out of Codex, and with no browser to open.
    private func codexLoginEnvironment() async -> [String: String] {
        var environment = AgentEnvironment.scrubbed(agentEnvironment(), path: await cleanedSessionPath())
            .filter { !CodexLaunch.forbiddenEnvironment.contains($0.key) }
        environment["BROWSER"] = "/usr/bin/true"
        return environment
    }

    // MARK: Claude

    /// `ClientMessage.openSignInTerminal`: opens Claude's sign-in in its terminal window on
    /// the sessions' tmux server (`openSignInTerminal(_:)`, the window `login-claude`), where
    /// the user signs in, and answers the window's name for the client to show. Codex signs
    /// in without one.
    func handleOpenSignInTerminal(_ agent: AgentKind, _ lifecycle: AgentLifecycle) async -> [ServerMessage] {
        guard agent == .claude else { return [.error(Self.noTerminalSignIn)] }
        guard await executablePath(.claude, lifecycle) != nil else { return [.error("\(agent.rawValue) is not installed")] }
        guard let window = await beginClaudeLogin(generation: nextLoginGeneration(.claude), lifecycle) else { return [] }
        return [.signInTerminal(agent: .claude, window: window)]
    }

    /// Opens the window and starts watching it; the window's name, or nil when it could not
    /// be opened (every client is told).
    @discardableResult
    private func beginClaudeLogin(generation: Int, _ lifecycle: AgentLifecycle) async -> String? {
        let window: String
        do {
            window = try await openSignInTerminal(.claude)
        } catch {
            broadcast(.loginFailed(agent: .claude, reason: Self.claudeTerminalFailedReason))
            return nil
        }
        await lifecycle.login.setClaudeActive()
        let signedInBefore = await lifecycle.inventory.probe(.claude)?.loggedIn == true
        Task { await self.followClaudeLogin(generation: generation, signedInBefore: signedInBefore, lifecycle) }
        return window
    }

    /// Watches Claude's sign-in from outside its window until the inventory reports it
    /// signed in (a change, when it already was), the window's command exits, or it runs out
    /// of time; stops quietly once a newer sign-in (or a cancel) has replaced it.
    private func followClaudeLogin(generation: Int, signedInBefore: Bool, _ lifecycle: AgentLifecycle) async {
        for look in 1...max(lifecycle.timing.loginPolls, 1) {
            try? await lifecycle.sleep(lifecycle.timing.loginPoll)
            guard isCurrentLogin(.claude, generation) else { return }
            let open = await signInTerminalIsOpen(.claude)
            guard open == false || look % Self.claudeLoginProbeEvery == 0 else { continue }
            // Claude's `auth status` alone: the rest of the inventory is not asked again.
            let signedIn = await lifecycle.inventory.refreshClaudeAuth() == true
            if open == false {
                await finishLogin(.claude, generation: generation, failure: signedIn ? nil : Self.loginEndedSignedOutReason, lifecycle)
                return
            }
            if signedIn, !signedInBefore {
                await finishLogin(.claude, generation: generation, failure: nil, lifecycle)
                return
            }
        }
        await finishLogin(.claude, generation: generation, failure: Self.loginTimedOutReason, lifecycle)
    }

    // MARK: Ending

    /// Ends sign-in `generation` of `agent`, unless a newer one (or a cancel) replaced it.
    private func finishLogin(_ agent: AgentKind, generation: Int, failure: String?, _ lifecycle: AgentLifecycle) async {
        guard isCurrentLogin(agent, generation) else { return }
        _ = nextLoginGeneration(agent)
        await endLogin(agent, lifecycle)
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

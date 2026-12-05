import Foundation
import MCProtocol

/// Which agent sign-ins are under way, one per agent (spec §6.7, §9.3):
///
/// - Claude: `claude auth login` in its terminal window (`HostEngine.openSignInTerminal(_:)`),
///   which the engine opens and closes; here only whether one is under way.
/// - Codex: a short-lived `codex app-server` (`CodexLogin`), kept here so a newer sign-in or
///   a cancel can stop it.
actor LoginCoordinator {
    private var claude = false
    private var codex: (token: Int, transport: any AgentTransport, callback: Int?)?
    private var tokens = 0

    /// The name of the agent's sign-in window (`TerminalHandoff.signInWindow`).
    static func windowName(_ agent: AgentKind) -> String { "login-" + agent.rawValue }

    func isActive(_ agent: AgentKind) -> Bool {
        agent == .codex ? codex != nil : claude
    }

    /// Claude's sign-in window is open.
    func setClaudeActive() {
        claude = true
    }

    /// Keeps the transport of a Codex sign-in, stopping an earlier one's. The token names
    /// this sign-in to `release`.
    func keep(codex transport: any AgentTransport) async -> Int {
        let earlier = codex?.transport
        tokens += 1
        codex = (tokens, transport, nil)
        _ = await earlier?.stop(grace: .zero)
        return tokens
    }

    /// Records the callback port of the page the Codex sign-in `token` gave the host, if it
    /// is still the current one.
    func setCallback(_ port: Int, codex token: Int) {
        if codex?.token == token { codex?.callback = port }
    }

    /// The Codex sign-in's callback port while it is under way.
    func codexCallback() -> Int? {
        codex?.callback
    }

    /// The Codex sign-in's process while it is under way.
    func codexTransport() -> (any AgentTransport)? {
        codex?.transport
    }

    /// Forgets the Codex sign-in `token` names, if it is still the current one: its process
    /// has stopped by itself.
    func release(codex token: Int) {
        if codex?.token == token { codex = nil }
    }

    /// Ends the agent's sign-in, if any: stops Codex's process; for Claude only the mark (the
    /// engine closes the window). Safe to call twice.
    func cancel(_ agent: AgentKind) async {
        guard agent == .codex else {
            claude = false
            return
        }
        let running = codex?.transport
        codex = nil
        _ = await running?.stop(grace: .zero)
    }
}

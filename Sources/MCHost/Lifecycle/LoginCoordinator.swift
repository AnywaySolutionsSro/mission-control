import Foundation
import MCProtocol

/// What runs each agent's sign-in, one per agent (spec §6.7, §9.3):
///
/// - Claude: `claude auth login` in a window of the host's private sign-in tmux server
///   (started from the GUI session, so Claude can write the login Keychain). The user signs
///   in in that window; the host types nothing into it and reads nothing from it.
/// - Codex: a short-lived `codex app-server` (`CodexLogin`), kept here so a newer sign-in or
///   a cancel can stop it.
actor LoginCoordinator {
    /// The private server's name: never the sessions' server.
    static let server = "mission-control-login"

    private let tmux: TmuxController
    private var window = false
    private var codex: (token: Int, transport: any AgentTransport)?
    private var tokens = 0

    init(tmux: TmuxController) {
        self.tmux = tmux
    }

    static func windowName(_ agent: AgentKind) -> String { "login-" + agent.rawValue }

    func isActive(_ agent: AgentKind) -> Bool {
        agent == .codex ? codex != nil : window
    }

    /// Starts Claude's sign-in window running `command`, replacing an earlier one.
    func openWindow(command: [String], cwd: URL, env: [String: String]) async throws(LifecycleFailure) {
        let name = Self.windowName(.claude)
        // A window left by an earlier sign-in (or an earlier host) would block the name.
        window = false
        try? await tmux.kill(name: name)
        do {
            try await tmux.start(name: name, cwd: cwd, env: env, command: command)
        } catch {
            throw LifecycleFailure("could not start the sign-in")
        }
        window = true
    }

    /// Whether Claude's sign-in window is still there: false once its command has exited
    /// (it does after signing in) or the window was killed; nil when tmux cannot say.
    func windowIsOpen() async -> Bool? {
        guard let live = try? await tmux.list() else { return nil }
        return live.contains(Self.windowName(.claude))
    }

    /// Keeps the transport of a Codex sign-in, stopping an earlier one's. The token names
    /// this sign-in to `release`.
    func keep(codex transport: any AgentTransport) async -> Int {
        let earlier = codex?.transport
        tokens += 1
        codex = (tokens, transport)
        _ = await earlier?.stop(grace: .zero)
        return tokens
    }

    /// Forgets the Codex sign-in `token` names, if it is still the current one: its process
    /// has stopped by itself.
    func release(codex token: Int) {
        if codex?.token == token { codex = nil }
    }

    /// Ends the agent's sign-in, if any: kills Claude's window, stops Codex's process. Safe
    /// to call twice.
    func cancel(_ agent: AgentKind) async {
        if agent == .codex {
            let running = codex?.transport
            codex = nil
            _ = await running?.stop(grace: .zero)
            return
        }
        guard window else { return }
        window = false
        try? await tmux.kill(name: Self.windowName(.claude))
    }
}

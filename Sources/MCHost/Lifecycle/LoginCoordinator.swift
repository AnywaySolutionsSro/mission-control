import Foundation
import MCProtocol

/// Runs an agent's sign-in command in a hidden window of the host's private sign-in tmux
/// server (started from the GUI session, so Claude can write the login Keychain), reads
/// its link and code, and types the code the user pastes back. One sign-in per agent.
actor LoginCoordinator {
    /// The private server's name: never the sessions' server.
    static let server = "mission-control-login"
    static let screenLines = 200

    private let tmux: TmuxController
    private let poll: Duration
    private let promptPolls: Int
    private let sleep: @Sendable (Duration) async throws -> Void
    private var active: Set<AgentKind> = []

    init(
        tmux: TmuxController, poll: Duration = .milliseconds(500), promptPolls: Int = 40,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.tmux = tmux
        self.poll = poll
        self.promptPolls = promptPolls
        self.sleep = sleep
    }

    static func windowName(_ agent: AgentKind) -> String { "login-" + agent.rawValue }

    func isActive(_ agent: AgentKind) -> Bool { active.contains(agent) }

    /// Starts `command` (replacing a sign-in of the same agent) and waits for its link.
    func begin(
        agent: AgentKind, command: [String], cwd: URL, env: [String: String]
    ) async throws(LifecycleFailure) -> LoginRequest {
        let name = Self.windowName(agent)
        // A window left by an earlier sign-in (or an earlier host) would block the name.
        active.remove(agent)
        try? await tmux.kill(name: name)
        do {
            try await tmux.start(name: name, cwd: cwd, env: env, command: command)
        } catch {
            throw LifecycleFailure("could not start the sign-in")
        }
        active.insert(agent)
        for _ in 0..<promptPolls {
            try? await sleep(poll)
            guard let screen = try? await tmux.capture(name: name, lines: Self.screenLines, joined: true) else { break }
            if let request = LoginScreen.request(agent: agent, screen: screen) { return request }
            if case .failed(let reason) = LoginScreen.outcome(agent: agent, screen: screen) {
                await cancel(agent)
                throw LifecycleFailure(reason)
            }
        }
        await cancel(agent)
        throw LifecycleFailure("the sign-in link did not appear")
    }

    /// Types Claude's code and Enter. The caller has validated it; it is never logged.
    func submit(agent: AgentKind, code: String) async throws(LifecycleFailure) {
        guard active.contains(agent) else { throw LifecycleFailure("no sign-in in progress") }
        do {
            try await tmux.sendText(name: Self.windowName(agent), text: code)
        } catch {
            throw LifecycleFailure("could not type the code")
        }
    }

    /// What the window shows; nil once its command has exited (it does on success and on
    /// most failures) or the sign-in was cancelled.
    func state(_ agent: AgentKind) async -> LoginScreen.Outcome? {
        let name = Self.windowName(agent)
        guard active.contains(agent), let live = try? await tmux.list(), live.contains(name) else { return nil }
        guard let screen = try? await tmux.capture(name: name, lines: Self.screenLines, joined: true) else {
            return .waiting
        }
        return LoginScreen.outcome(agent: agent, screen: screen)
    }

    /// Ends the sign-in window, if any. Safe to call twice.
    func cancel(_ agent: AgentKind) async {
        guard active.remove(agent) != nil else { return }
        try? await tmux.kill(name: Self.windowName(agent))
    }
}

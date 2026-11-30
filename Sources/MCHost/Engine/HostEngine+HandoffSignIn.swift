import Foundation
import MCProtocol

/// Beside the hand-off itself: Claude's sign-in in a visible terminal window, and what keeps
/// requests away from a session whose conversation is open in a terminal.
extension HostEngine {
    // MARK: Sessions in a terminal

    /// Why a structured-session request (a message, a command, a mode, a search, a model
    /// change, a restart) must not reach `session`'s driver; nil when it may: the window
    /// of a session in a terminal is the user's.
    static func driveRefusal(for session: SessionInfo) -> String? {
        session.drive == .terminal ? inTerminalReason : nil
    }

    /// The answer to an interrupt of a session in a terminal: refused, that window is the
    /// user's. Nil for any other session, or an unknown one: `interruptSession` answers it.
    func terminalInterruptRefusal(_ sessionId: String) -> [ServerMessage]? {
        guard let session = (try? session(sessionId)) ?? nil, session.drive == .terminal else { return nil }
        return [.error(Self.inTerminalReason)]
    }

    /// The answer to an interrupt of a session whose agent is not running.
    static let noTurnReason = "no turn is running"

    // MARK: Sign-in in a terminal

    /// "Open sign-in in terminal" (spec §6.7, §9.3): starts the agent's own sign-in in a
    /// window the user can see and type in, and returns the window's tmux name
    /// (`login-claude`). It is on the sessions' tmux server, not the private sign-in one,
    /// because that is the server a client's terminal attaches to: the Studio's directly,
    /// a laptop's through `mc-relay`, which accepts this name. A second call while the
    /// window is open returns the same name and restarts nothing.
    ///
    /// The window gets the login shell's `PATH` and no browser of its own. Completion is
    /// seen from outside (`claude auth status`); the host types and reads nothing.
    ///
    /// One open per agent at a time: a caller that arrives while one is under way gets its
    /// result. Whoever serves a client message with this checks presence first: it is for a
    /// local client, or a remote one with a proof.
    func openSignInTerminal(_ agent: AgentKind) async throws(HandoffRefusal) -> String {
        if let underway = handoffs.signIns[agent] { return try await underway.value.get() }
        let opening = Task { await self.startSignIn(agent) }
        handoffs.signIns[agent] = opening
        let result = await opening.value
        handoffs.signIns[agent] = nil
        return try result.get()
    }

    private func startSignIn(_ agent: AgentKind) async -> Result<String, HandoffRefusal> {
        let scrubbed = AgentEnvironment.scrubbed(agentEnvironment(), path: await cleanedSessionPath())
        var env = Self.terminalEnvironment(scrubbed, for: agent)
        env["BROWSER"] = "/usr/bin/true"
        do throws(HandoffFailure) {
            let name = try await handoff.openSignIn(agent, cwd: paths.root, env: env)
            log("host: the \(agent.rawValue) sign-in is open in a terminal")
            return .success(name)
        } catch {
            log("host: opening the \(agent.rawValue) sign-in in a terminal failed")
            return .failure(HandoffRefusal(error))
        }
    }

    /// Whether the agent's sign-in window is still there: false once its command has
    /// exited (it does after signing in); nil when tmux cannot say.
    func signInTerminalIsOpen(_ agent: AgentKind) async -> Bool? {
        await handoff.signInIsOpen(agent)
    }

    /// Ends the agent's sign-in window, if any. False when it could not be seen to close.
    @discardableResult
    func closeSignInTerminal(_ agent: AgentKind) async -> Bool {
        do throws(HandoffFailure) {
            try await handoff.closeSignIn(agent)
            return true
        } catch {
            log("host: the \(agent.rawValue) sign-in window did not close")
            return false
        }
    }
}

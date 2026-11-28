import Foundation
import MCProtocol

/// Starting Codex sessions and the hooks only they report (C2).
///
/// Codex's first-run dialogs (trust this folder, hooks need review) write the user's global
/// `~/.codex/config.toml` when accepted, so Mission Control never answers them and never
/// sends approvals as keystrokes. Until a Codex session's first hook arrives, one of them
/// may be on screen (or the user declined our hooks, and Codex asks in its own prompt), so
/// the session needs the user in the terminal and the host refuses to type into it.
extension HostEngine {
    static let unknownAgentReason = "unknown agent"
    static let codexMissingReason = "codex not found"
    static let needsTerminalReason = "session needs the terminal"

    /// What starts a session's agent.
    enum AgentLauncher: Equatable {
        case claude
        case codex(path: String)
    }

    func agentLauncher(_ agent: AgentKind) -> Result<AgentLauncher, PromptError> {
        switch agent {
        case .claude: .success(.claude)
        case .codex: config.codexPath.map { .success(.codex(path: $0)) } ?? .failure(PromptError(Self.codexMissingReason))
        case .unknown: .failure(PromptError(Self.unknownAgentReason))
        }
    }

    /// What a new session's command line is built from, besides its agent and folder.
    struct AgentLaunch {
        let sessionId: String
        let mode: PermissionMode
        let prompt: String?
        /// The validated model and effort (`LaunchFlags`).
        let choice: LaunchChoice
    }

    /// Claude reads its hooks from a per-session settings file, written here; Codex gets
    /// them as `-c` overrides that are the same for every session.
    func writeLaunchSettings(_ launcher: AgentLauncher, sessionId: String) throws {
        guard launcher == .claude else { return }
        _ = try paths.writeSettings(try WorkerSettings.make(hookBinary: hookBinary), sessionId: sessionId)
    }

    /// The agent's command line. Codex is told the folder it runs in (`directory`: the
    /// project, or the session's worktree); Claude reads the settings file of the session.
    func launchCommand(_ launcher: AgentLauncher, _ launch: AgentLaunch, directory: String) throws -> [String] {
        switch launcher {
        case .claude:
            return ClaudeCommand.arguments(
                claudePath: config.claudePath, sessionId: launch.sessionId,
                settings: try paths.settingsURL(sessionId: launch.sessionId), mode: launch.mode,
                prompt: launch.prompt, extra: LaunchFlags.claude(launch.choice))
        case .codex(let path):
            return try CodexCommand.arguments(
                codexPath: path, hookBinary: hookBinary, projectPath: directory, mode: launch.mode,
                prompt: launch.prompt, extra: LaunchFlags.codex(launch.choice))
        }
    }

    /// What the agent itself reads from its environment, besides the session's id and socket.
    static func agentEnvironment(_ launcher: AgentLauncher) -> [String: String] {
        switch launcher {
        case .claude: ClaudeCommand.environment
        case .codex: [:]
        }
    }

    // MARK: - Needs the terminal

    /// A Codex session none of whose hooks has ever reached the host (the store remembers
    /// across restarts): clients see it as `SessionInfo.needsTerminal` (`flagged`), and the
    /// host does not type into it.
    func awaitsCodexHook(_ session: SessionInfo) -> Bool {
        session.agent == .codex && !codexHooksSeen.contains(session.id)
    }

    /// Whether clients see the session flagged `needsTerminal`: stalled on a screen nobody
    /// recognises, or a Codex session before its first hook. `false` for an unknown one.
    public func needsTerminal(sessionId: String) -> Bool {
        guard let session = try? session(sessionId) else { return false }
        return flagged(session).needsTerminal == true
    }

    /// Any hook from a Codex session means its dialogs are behind it and our hooks run:
    /// the flag clears, and clients hear of it.
    func noteHook(from sessionId: String) {
        guard let session = try? session(sessionId), awaitsCodexHook(session) else { return }
        codexHooksSeen.insert(sessionId)
        do {
            // Kept, so a host restart does not send the user back to the terminal.
            try store.markHooksSeen(sessionId: sessionId)
            try emit(.sessionUpdated(session))
        } catch {
            // It still counts for this run; clients catch up with the session's next update.
            log("host: recording the first hook of session \(sessionId) failed: \(error)")
        }
    }

    /// Typing into a session that may show a dialog could answer it: a Codex session before
    /// its first hook, and any session showing a trust question (Enter, or a digit, would
    /// pick one of its options).
    func terminalOnlyRefusal(_ sessionId: String) -> [ServerMessage]? {
        guard let session = try? session(sessionId) else { return nil }
        if awaitsCodexHook(session) { return [.error(Self.needsTerminalReason)] }
        return dialogState.trust[session.id] == nil ? nil : [.error(Self.trustFirstReason)]
    }

    // MARK: - Lifecycle hooks

    /// `sessionStart` and `preToolUse`, the lifecycle hooks both agents report: handled by
    /// the session's agent (Claude's state machine is in HostEngine+Lifecycle.swift).
    func sharedLifecycle(_ envelope: HookEnvelope) async {
        if let session = try? session(envelope.sessionId), session.agent == .codex {
            await codexLifecycle(session, envelope)
        } else if envelope.kind == .sessionStart {
            await sessionStarted(envelope)
        } else {
            markWorking(envelope.sessionId)
        }
    }

    private func codexLifecycle(_ session: SessionInfo, _ envelope: HookEnvelope) async {
        if envelope.kind == .sessionStart {
            await codexSessionStarted(session, payload: envelope.payload)
        } else if session.status != .waitingOnMe {
            // A tool is about to run. A pending approval keeps the session waiting on the user.
            _ = setStatus(of: session.id, to: .working)
        }
    }

    /// Anything on the hook socket could have sent `transcript_path`, so here it is only
    /// bounded (and `~/` read as the home directory). `transcriptMoved` hands it to the one
    /// validator, `CodexRolloutPath`: an existing rollout file of this user under
    /// `~/.codex/sessions`, or it is ignored.
    private func codexSessionStarted(_ session: SessionInfo, payload: JSONValue) async {
        // Codex names its own thread: a restart or resume needs it (`codex resume <id>`).
        if let thread = payload["session_id"]?.stringValue {
            noteConversation(of: session.id, conversationId: thread)
        }
        guard let raw = HookFields.boundedPath(payload["transcript_path"]) else {
            log("host: Codex session \(session.id) started without a usable transcript path")
            return
        }
        let path = raw.hasPrefix("~/") ? NSHomeDirectory() + raw.dropFirst() : raw
        await transcriptMoved(sessionId: session.id, path: path)
    }
}

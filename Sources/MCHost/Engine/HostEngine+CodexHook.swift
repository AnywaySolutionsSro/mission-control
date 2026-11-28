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

    /// Claude reads its hooks from a per-session settings file; Codex gets them as `-c`
    /// overrides that are the same for every session.
    func launchCommand(
        _ launcher: AgentLauncher, sessionId: String, projectPath: String, mode: PermissionMode, prompt: String?
    ) throws -> [String] {
        switch launcher {
        case .claude:
            let settings = try paths.writeSettings(try WorkerSettings.make(hookBinary: hookBinary), sessionId: sessionId)
            return ClaudeCommand.arguments(claudePath: config.claudePath, settings: settings, mode: mode, prompt: prompt)
        case .codex(let path):
            return try CodexCommand.arguments(
                codexPath: path, hookBinary: hookBinary, projectPath: projectPath, mode: mode, prompt: prompt)
        }
    }

    // MARK: - Needs the terminal

    /// A Codex session none of whose hooks has reached this host run. The flag is not yet
    /// in `SessionInfo` (integration: H4's `needsTerminal`), so clients cannot see it.
    public func needsTerminal(sessionId: String) -> Bool {
        guard let session = try? session(sessionId) else { return false }
        return session.agent == .codex && !codexHooksSeen.contains(sessionId)
    }

    /// Any hook from a Codex session means its dialogs are behind it and our hooks run.
    func noteHook(from sessionId: String) {
        guard let session = try? session(sessionId), session.agent == .codex else { return }
        codexHooksSeen.insert(sessionId)
    }

    /// Typing into a session that may show a dialog could answer it.
    func terminalOnlyRefusal(_ sessionId: String) -> [ServerMessage]? {
        needsTerminal(sessionId: sessionId) ? [.error(Self.needsTerminalReason)] : nil
    }

    // MARK: - Lifecycle hooks

    /// `sessionStart` and `preToolUse`. Only Codex sessions send them today; Claude's
    /// lifecycle hooks are H3's and are ignored here.
    func codexLifecycle(_ envelope: HookEnvelope) {
        guard let session = try? session(envelope.sessionId), session.agent == .codex else { return }
        if envelope.kind == .sessionStart {
            codexSessionStarted(session, payload: envelope.payload)
        } else if session.status != .waitingOnMe {
            // A tool is about to run. A pending approval keeps the session waiting on the user.
            _ = setStatus(of: session.id, to: .working)
        }
    }

    /// `mc-hook` already checked `transcript_path`; the host checks it again against its own
    /// home directory, because anything on the hook socket could have sent it.
    private func codexSessionStarted(_ session: SessionInfo, payload: JSONValue) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard let raw = payload["transcript_path"]?.stringValue,
              let path = CodexTranscriptPath.validated(raw, home: home)
        else {
            log("host: Codex session \(session.id) started without a usable transcript path")
            return
        }
        transcriptMoved(sessionId: session.id, path: path)
    }

    // MARK: - Stub until H2 (timeline service) lands

    /// Stand-in for H2's `transcriptMoved(sessionId:path:)`, which points the session's
    /// transcript reader at `path`. Delete this when merging H2.
    func transcriptMoved(sessionId: String, path: String) {
        log("host: the transcript of session \(sessionId) is \(path)")
    }
}

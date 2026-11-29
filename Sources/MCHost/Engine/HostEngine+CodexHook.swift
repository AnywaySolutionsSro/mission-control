import Foundation
import MCProtocol

/// The hooks only Codex sessions report (C2), for what is left of the terminal engine.
///
/// Codex's first-run dialogs (trust this folder, hooks need review) write the user's global
/// `~/.codex/config.toml` when accepted, so Octopod never answers them and never
/// sends approvals as keystrokes. Until a Codex session's first hook arrives, one of them
/// may be on screen (or the user declined our hooks, and Codex asks in its own prompt), so
/// the session needs the user in the terminal and the host refuses to type into it.
extension HostEngine {
    static let needsTerminalReason = "session needs the terminal"

    // MARK: - What is left of the hook intake

    /// A hook of a session the terminal engine still runs. It never carries a verdict: a
    /// permission request gets none, because approvals go only through the agents' own
    /// protocols (`HostEngine+Approvals`).
    public func handleHook(_ envelope: HookEnvelope) async -> HookReply {
        logHook(envelope)
        noteHook(from: envelope.sessionId)
        noteRun(envelope)
        noteActivity(of: envelope.sessionId)
        switch envelope.kind {
        case .notification:
            attentionAsked(envelope)
        case .stop:
            // With work still running in the background Claude continues by itself: not finished.
            if let session = setStatus(of: envelope.sessionId, to: .idle), !hasBackgroundWork(session.id) {
                notify(.finished, session: session)
            }
        case .stopFailure:
            if let session = setStatus(of: envelope.sessionId, to: .errored) {
                notify(AttentionPush.kind(forStopError: envelope.payload["error"]?.stringValue), session: session)
            }
            await noteStopFailure(envelope)
        case .sessionStart, .preToolUse:
            // Both agents report these two; each has its own handling.
            await sharedLifecycle(envelope)
        case .postToolUse, .postToolUseFailure, .permissionRequest, .userPromptSubmit, .preCompact, .postCompact, .sessionEnd, .subagentStart, .subagentStop:
            // No verdict for a permission request; the rest follows the driver's events.
            break
        case .statusLine:
            // Usage and metrics come from the drivers' events now (`HostEngine+Usage`).
            break
        }
        return HookReply(verdict: nil, message: nil, requestId: envelope.requestId)
    }

    private func attentionAsked(_ envelope: HookEnvelope) {
        guard let type = envelope.payload["notification_type"]?.stringValue,
              Self.attentionTypes.contains(type),
              let session = setStatus(of: envelope.sessionId, to: .waitingOnMe)
        else { return }
        notify(.question, session: session)
    }

    // MARK: - Needs the terminal

    /// A Codex session none of whose hooks has reached the host in this run: clients see it as `SessionInfo.needsTerminal` (`flagged`), and the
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

    /// `sessionStart` and `preToolUse`, the lifecycle hooks both agents report. Only a Codex
    /// session's are handled: a session's state follows its driver's events
    /// (`HostEngine+DriveEvents`), and Claude's hook state machine is gone.
    func sharedLifecycle(_ envelope: HookEnvelope) async {
        guard let session = try? session(envelope.sessionId), session.agent == .codex else { return }
        await codexLifecycle(session, envelope)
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
        // `~/` is the home the host was given; without one the path stays as written and
        // is not a rollout the timeline accepts.
        var path = raw
        if let agentHome, raw.hasPrefix("~/") { path = agentHome + raw.dropFirst() }
        await transcriptMoved(sessionId: session.id, path: path)
    }
}

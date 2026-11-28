import Foundation
import MCProtocol

/// The session state machine driven by Claude Code's lifecycle hooks. Permission requests,
/// notifications and stops keep their own handling in `HostEngine.handleHook`:
///
/// - `UserPromptSubmit`, `PreToolUse`, `PostToolUse(Failure)`, `SubagentStart/Stop`,
///   `PreCompact` → working, unless a decision of the session is still pending.
/// - `SessionStart` (startup, clear, resume, fork) → idle when it was working, and its
///   `transcript_path` is followed to the session's (possibly new) transcript.
/// - `SessionEnd` → done and marked for cleanup, unless the process goes on (clear, resume).
extension HostEngine {
    /// `SessionEnd` reasons after which the same process carries on with another session.
    static let continuingEndReasons: Set<String> = ["clear", "resume"]
    /// `SessionStart` sources that begin waiting for a prompt (`compact` continues a turn).
    static let promptWaitingSources: Set<String> = ["startup", "clear", "resume", "fork"]

    /// The agent is busy. A pending decision keeps the session waiting on the user: a
    /// parallel tool call must not hide the question.
    func markWorking(_ sessionId: String) {
        do {
            guard let session = try session(sessionId), session.status != .working,
                  try !store.pendingDecisions().contains(where: { $0.sessionId == sessionId })
            else { return }
            try transition(session, to: .working)
        } catch {
            log("host: updating a session failed: \(error)")
        }
    }

    func sessionStarted(_ envelope: HookEnvelope) async {
        let report = LifecycleReport(payload: envelope.payload)
        do {
            guard let session = try session(envelope.sessionId) else { return }
            endedSessions.remove(session.id)
            // The conversation a restart or resume continues (it changes on `/clear` and fork).
            if let conversation = envelope.payload["session_id"]?.stringValue {
                noteConversation(of: session.id, conversationId: conversation)
            }
            if let raw = report.transcriptPath {
                // Never the raw path in the log: it is the agent's text.
                if let path = HookFields.transcriptPath(raw, home: NSHomeDirectory()) {
                    await transcriptMoved(sessionId: session.id, path: path)
                } else {
                    log("host: session \(session.id) reported a transcript outside ~/.claude/projects; ignored")
                }
            }
            if let source = report.source, Self.promptWaitingSources.contains(source), session.status == .working {
                try transition(session, to: .idle)
            }
        } catch {
            log("host: updating a session failed: \(error)")
        }
    }

    func sessionEnded(_ envelope: HookEnvelope) {
        let report = LifecycleReport(payload: envelope.payload)
        if let reason = report.reason, Self.continuingEndReasons.contains(reason) { return }
        guard let session = setStatus(of: envelope.sessionId, to: .done) else { return }
        endedSessions.insert(session.id)
    }
}

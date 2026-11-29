import Foundation
import MCProtocol

/// Trust questions (R1 H4-1, V1 M5). An agent asks before it works in a folder it has not
/// seen: accepting lets that folder's own hooks, MCP servers and permission rules run,
/// outside Octopod's approvals. The host never answers such a question by itself.
/// It tells clients (`SessionInfo.trustPrompt`, a "Trust this folder?" card) and, for Claude
/// Code, presses the dialog's own answer only when the user clicks. A Codex dialog is never
/// given a key at all: accepting it writes the user's global Codex configuration, and its
/// Escape opens the user's other projects, so the card sends the user to the terminal.
extension HostEngine {
    static let noTrustQuestionReason = "no trust question is waiting in this session"
    static let trustQuestionGoneReason = "the trust question is no longer on the session's screen"
    static let trustFirstReason = "answer the session's trust question first"

    /// Sets, changes or (with nil) clears the question a session shows, and tells clients.
    /// A session that is gone gets none, and a change that cannot be announced is not made.
    func setTrustPrompt(_ prompt: TrustPrompt?, for sessionId: String) {
        let previous = dialogState.trust[sessionId]
        guard prompt != previous else { return }
        do {
            guard let session = try session(sessionId) else { return }
            dialogState.trust[sessionId] = prompt
            try emit(.sessionUpdated(session))
            // Asking is worth a push; an answer is not.
            if prompt != nil, previous == nil { notify(.question, session: session) }
        } catch {
            dialogState.trust[sessionId] = previous
            log("host: announcing the trust question of session \(sessionId) failed: \(error)")
        }
    }

    /// Reads (never types into) the pane of a Codex session that has not reported a hook
    /// yet, and shows or clears its first-run dialog as the session's trust question.
    func lookForCodexDialog(in session: SessionInfo) async {
        guard awaitsCodexHook(session) else { return }
        let dialog = await dialogs.codexDialog(name: session.name)
        // Its first hook may have arrived meanwhile: then the dialogs are behind it.
        guard let current = try? self.session(session.id), awaitsCodexHook(current) else { return }
        setTrustPrompt(dialog.map(TrustPrompt.init), for: session.id)
    }

    /// The user's click on a "Trust this folder?" card. Only Claude Code's folder question
    /// is answered from here, and only while the host has seen it on that session's screen;
    /// the keys go out only if it is still there now.
    func answerTrustPrompt(_ sessionId: String, trust: Bool) async -> [ServerMessage] {
        let found: SessionInfo?
        do {
            found = try session(sessionId)
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
        guard let session = found else { return [.error(HostErrorText.unknownSession)] }
        // The answer is typed into a pane: never into a session a driver or a terminal runs.
        if let reason = Self.paneRefusal(for: session) { return [.error(reason)] }
        guard session.agent == .claude, dialogState.trust[session.id] == .folder else {
            return [.error(Self.noTrustQuestionReason)]
        }
        switch await dialogs.answerTrust(name: session.name, trust: trust) {
        case .answered:
            log("host: the user \(trust ? "trusted" : "declined") the folder of session \(session.id)")
            noteActivity(of: session.id)
            // Trusted, Claude goes on starting: its other launch dialogs may follow.
            if trust { watchLaunch(of: session) }
            return []
        case .failed:
            log("host: could not answer the trust question of session \(session.id)")
            return [.error("tmux failed")]
        case .busy, .awaitsUser, .unrecognised:
            setTrustPrompt(nil, for: session.id)
            return [.error(Self.trustQuestionGoneReason)]
        }
    }
}

extension TrustPrompt {
    init(_ dialog: CodexDialog) {
        switch dialog {
        case .folderTrust: self = .folder
        case .hookReview: self = .hooks
        }
    }
}

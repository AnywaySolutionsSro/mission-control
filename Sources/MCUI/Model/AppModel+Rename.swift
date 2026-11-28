import Foundation
import MCProtocol

/// Naming sessions (W4-NAME): the open session's header turns its name into a text field
/// (a click on the name, Rename in its "…" menu, ⌘⇧R, or Rename… in a session's context
/// menu, which opens the session first). Return saves, Escape cancels. The name is only shown;
/// the host checks it as this does (`SessionTitle`) and keeps the tmux name its own.
extension AppModel {
    /// Opens the session (when another is shown) and starts naming it.
    public func beginRename(sessionId: String) {
        guard let session = sessionRows.first(where: { $0.id == sessionId }), !isGone(sessionId) else { return }
        if !isShowingSession || selection.sessionId != sessionId {
            switchToSession(sessionId)
        }
        endingSessionId = nil
        renameDraft = session.title ?? ""
        renamingSessionId = sessionId
    }

    /// ⌘⇧R: names the shown, live session.
    func renameShown() -> Bool {
        guard isShowingSession, let session = selectedSession, !isGone(session.id) else { return false }
        beginRename(sessionId: session.id)
        return true
    }

    /// Return in the field: sends the name when it changed and closes the field. A name the
    /// host would refuse keeps the field open with the reason.
    public func commitRename() {
        guard let id = renamingSessionId else { return }
        switch SessionTitle.check(renameDraft) {
        case .failure(let refusal):
            renameError = refusal.message
        case .success(let title):
            endRename()
            renameSession(sessionId: id, title: title)
        }
    }

    public func cancelRename() {
        endRename()
    }

    /// Sends a session's new name (`nil` clears it) unless it is unchanged, gone or the
    /// host is out of reach. The host's `sessionUpdated` shows it.
    public func renameSession(sessionId: String, title: String?) {
        guard let session = sessions.first(where: { $0.id == sessionId }), session.title != title else { return }
        guard connection == .connected else {
            showToast(.error, "Not connected: the session keeps its name")
            return
        }
        sendScoped(.renameSession(sessionId: sessionId, title: title))
    }

    private func endRename() {
        renamingSessionId = nil
        renameError = nil
        editingFields.remove(.sessionName)
    }
}

import Foundation
import MCProtocol

/// Command answers no panel, sign-in or rewind takes (`applyCommandOutput`), as cards above
/// the composer: an export's link, a review's text, a compact's "Done.".
extension AppModel {
    /// A new card for `sessionId`'s answer (the caller checked the session is live).
    func showCommandCard(sessionId: String, command: SessionCommand.Name, output: CommandOutput) {
        commandOutputSequence &+= 1
        commandOutputs[sessionId] = ShownCommandOutput(id: commandOutputSequence, command: command, output: output)
    }

    /// × or Escape: the card goes.
    public func dismissCommandOutput(sessionId: String) {
        commandOutputs[sessionId] = nil
    }

    /// Escape with the shown session's answer on screen (and nothing in front of it).
    func dismissShownOutput() -> Bool {
        guard isShowingSession, let id = selection.sessionId, commandOutputs[id] != nil else { return false }
        dismissCommandOutput(sessionId: id)
        return true
    }
}

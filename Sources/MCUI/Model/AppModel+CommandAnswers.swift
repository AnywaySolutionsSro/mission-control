import Foundation
import MCProtocol

/// Command answers (`commandOutput`) as cards above the composer. Rewind answers belong to
/// the rewind surface and are not shown here.
extension AppModel {
    /// A command's answer for a session this client knows, as a new card.
    func applyCommandOutput(sessionId: String, command: SessionCommand.Name, output: CommandOutput) {
        guard command != .rewindFiles, sessions.contains(where: { $0.id == sessionId }) else { return }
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

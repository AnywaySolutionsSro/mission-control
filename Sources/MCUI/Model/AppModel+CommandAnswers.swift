import Foundation
import MCProtocol

/// Command answers (`commandOutput`) as cards above the composer, and the rewind they may
/// confirm.
extension AppModel {
    /// A command's answer for a session this client knows, as a new card. A rewind preview
    /// carries the item of this client's last dry run; any other answer forgets that dry run.
    func applyCommandOutput(sessionId: String, command: SessionCommand.Name, output: CommandOutput) {
        guard sessions.contains(where: { $0.id == sessionId }) else { return }
        commandOutputSequence &+= 1
        let shown = ShownCommandOutput(
            id: commandOutputSequence, command: command, output: output, rewindItem: rewindPreviews[sessionId])
        if shown.rewindItem == nil {
            rewindPreviews[sessionId] = nil
        }
        commandOutputs[sessionId] = shown
    }

    /// × or Escape: the card goes, and with it any rewind it offered.
    public func dismissCommandOutput(sessionId: String) {
        commandOutputs[sessionId] = nil
        rewindPreviews[sessionId] = nil
    }

    /// The preview's "Rewind files": offered only while the shown card previews the dry run
    /// this client sent last, for the same item.
    public func canConfirmRewind(sessionId: String) -> Bool {
        guard let item = commandOutputs[sessionId]?.rewindItem else { return false }
        return rewindPreviews[sessionId] == item
    }

    /// Sends the rewind the preview showed, without `dryRun`. Checked again here; kept on
    /// screen when it could not be sent.
    public func confirmRewind(sessionId: String) {
        guard canConfirmRewind(sessionId: sessionId), let item = commandOutputs[sessionId]?.rewindItem,
              runSessionCommand(.rewindFiles(itemId: item, dryRun: false), sessionId: sessionId) else { return }
        rewindPreviews[sessionId] = nil
        commandOutputs[sessionId] = nil
    }

    /// Escape with the shown session's answer on screen (and nothing in front of it).
    func dismissShownOutput() -> Bool {
        guard isShowingSession, let id = selection.sessionId, commandOutputs[id] != nil else { return false }
        dismissCommandOutput(sessionId: id)
        return true
    }
}

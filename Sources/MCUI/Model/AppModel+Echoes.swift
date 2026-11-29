import Foundation
import MCProtocol

/// The echoes of sent messages in the held conversations (spec §8a.1, `OptimisticEcho`).
///
/// An echo is drawn when a message is sent and stays until one of these:
/// - the host's item with its id arrives (the store takes it over, `TimelineStore.ingest`);
/// - the host shows it under an id of its own (`noteShown`, matched by text);
/// - a take-back the host dropped, or "Send again" under a new id;
/// - a reset of the conversation, when the message no longer has a chip (it settled);
/// - the session ended.
/// A message whose turn ended keeps its echo (drawn as a plain bubble) until its item comes,
/// so the bubble never blinks out between the turn's end and the host's item.
extension AppModel {
    /// Draws `input`'s echo in `sessionId`'s conversation, if it is held.
    func showEcho(of input: SentInput, in sessionId: String) {
        timelines[sessionId]?.addEcho(OptimisticEcho.item(clientId: input.id, text: input.text, at: input.sentAt))
    }

    func removeEchoes(_ itemIds: [String], in sessionId: String) {
        guard !itemIds.isEmpty else { return }
        timelines[sessionId]?.removeEchoes(Set(itemIds))
    }

    /// Echoes whose message no longer has a chip.
    func removeEchoesWithoutChips(in sessionId: String) {
        guard let store = timelines[sessionId], !store.echoIds.isEmpty else { return }
        let pending = Set(sentInputs.pending(for: sessionId).map(\.itemId))
        store.removeEchoes(Set(store.echoIds.filter { !pending.contains($0) }))
    }

    /// The rows of `sessionId` the user may rewind or fork to: the host's, never an echo.
    func hostRows(of sessionId: String) -> [TimelineRow] {
        guard let store = timelines[sessionId] else { return [] }
        return store.rows.filter { !store.isLocal($0.id) }
    }
}

import Foundation
import MCProtocol

/// The "Needs you" queue's inputs and intents.
extension AppModel {
    /// The session on screen, whose items need no telling.
    var viewedSessionId: String? {
        selection.area == .sessions ? selection.sessionId : nil
    }

    /// Re-derives the queue from the current sessions, pending cards, search and clock.
    func rebuildAttention() {
        let input = AttentionDerivation.Input(
            sessions: sessions, cards: pendingCards, now: clock(),
            stuckAfter: attention.stuckAfter(), signals: attention.signals
        )
        attention.rebuild(input, query: query, viewing: viewedSessionId)
    }

    /// The item's primary action: an approval selects its card in the inbox; anything
    /// else opens its session (which shows the terminal, the login and the result).
    public func openAttention(_ item: AttentionItem) {
        if let decision = item.decisionId {
            show(.inbox)
            select(decision: decision)
            return
        }
        attention.markSeen(item.id)
        guard sessions.contains(where: { $0.id == item.sessionId }) else { return }
        show(.sessions)
        select(session: item.sessionId)
    }

    /// Opens the item with this id, if it is still in the queue (a notification's click).
    public func openAttention(id: String) {
        guard let item = attention.item(id: id) else {
            show(.inbox)
            return
        }
        openAttention(item)
    }
}

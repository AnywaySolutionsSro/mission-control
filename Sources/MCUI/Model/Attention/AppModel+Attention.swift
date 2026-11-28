import Foundation
import MCProtocol

/// The "Needs you" queue's inputs and intents.
extension AppModel {
    /// The session on screen, whose items need no telling.
    var viewedSessionId: String? {
        selection.area == .sessions ? selection.sessionId : nil
    }

    /// The share of a subscription window from which a stopped session reads as "limit reached".
    static let limitPercent = 95.0

    /// What the host says about a session beyond its row: its agent's sign-in ended (the
    /// lifecycle state), or it stopped while the Claude subscription was at its limit.
    var attentionSignals: AttentionSignals {
        let needsLogin = sessionsNeedingLogin
        let atLimit = Self.isAtLimit(usage, now: clock())
        return AttentionSignals(
            loginRequired: { needsLogin.contains($0.id) },
            limitReached: { atLimit && $0.agent == .claude && $0.status == .errored }
        )
    }

    /// True while either window of the subscription is at `limitPercent` and has not reset.
    static func isAtLimit(_ usage: SubscriptionUsage?, now: Date) -> Bool {
        guard let usage else { return false }
        let windows = [
            (usage.fiveHourPercent, usage.fiveHourResetsAt), (usage.sevenDayPercent, usage.sevenDayResetsAt),
        ]
        return windows.contains { percent, resetsAt in
            (percent ?? 0) >= limitPercent && (resetsAt.map { $0 > now } ?? true)
        }
    }

    /// The host's lifecycle state of one session: whether its agent must sign in again.
    func applyLifecycle(_ state: SessionLifecycleState) {
        if state.needsLogin {
            sessionsNeedingLogin.insert(state.sessionId)
        } else {
            sessionsNeedingLogin.remove(state.sessionId)
        }
        rebuildAttention()
    }

    /// Re-derives the queue from the current sessions, pending cards, search and clock.
    func rebuildAttention() {
        let input = AttentionDerivation.Input(
            sessions: sessions, cards: pendingCards, now: clock(),
            stuckAfter: attention.stuckAfter(), signals: attentionSignals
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

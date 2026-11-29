import Foundation
import MCProtocol

/// The composer always sends (spec §8): Return hands the message to the host at once,
/// whether or not the agent works, and nothing waits for an answer. A message sent into a
/// running turn shows as a pending chip under the conversation until the conversation
/// shows it; the host's `inputState` says whether the agent took it into the current step
/// or an interrupt dropped it (then "Send again"). There is no local queue: the only
/// holding back is the offline queue while the link comes back (`AppModel+Offline`).
extension AppModel {
    /// Sends the selected session's draft and clears it; while the link is coming back it
    /// is queued and sent on reconnect (`sendText`). Refused (draft kept) when it is blank,
    /// the session is gone, or the host is unreachable for good.
    public func sendComposer() {
        guard canWriteToSession, let id = selection.sessionId,
              sessions.contains(where: { $0.id == id }) else { return }
        guard !attachments.hasAttachments(id) else { return sendComposerWithAttachments(id) }
        let text = (composerDrafts[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        sendText(sessionId: id, text: text)
        composerDrafts[id] = nil
        conversationJumpedToLatest()
    }

    /// The pending chips of `sessionId`, oldest first.
    public func pendingInputs(for sessionId: String) -> [SentInput] {
        sentInputs.pending(for: sessionId)
    }

    /// Sends `text` to the session now, under a fresh `clientId`, and shows its chip: one
    /// message in the outbox, nothing awaited.
    func deliver(_ text: String, to sessionId: String) {
        let input = SentInput(id: UUID(), text: text, sentAt: clock())
        sentInputs = sentInputs.adding(input, to: sessionId)
        onSend(.sendText(sessionId: sessionId, text: text, clientId: input.id))
    }

    /// "Take back" on a message the agent has not taken yet: the host is asked to cancel
    /// it, the chip goes, and its text comes back to an empty composer.
    public func cancelSent(_ id: UUID, sessionId: String) {
        guard connection == .connected, let input = sentInputs.input(id, in: sessionId) else { return }
        sentInputs = sentInputs.removing(id, from: sessionId)
        onSend(.cancelInput(sessionId: sessionId, clientId: id))
        if composerDraft(for: sessionId).isEmpty {
            setComposerDraft(input.text, for: sessionId)
        }
    }

    /// "Send again" on a message an interrupt dropped: sent anew, under a new `clientId`.
    public func sendAgain(_ id: UUID, sessionId: String) {
        guard let input = sentInputs.input(id, in: sessionId), input.state == .dropped else { return }
        sentInputs = sentInputs.removing(id, from: sessionId)
        sendText(sessionId: sessionId, text: input.text)
    }

    // MARK: Host answers

    /// What became of a sent message. Delivered and already in the conversation: its chip
    /// goes now; otherwise it waits, marked, for the conversation to show it.
    func applyInputState(sessionId: String, clientId: UUID, state: InputState) {
        let next = sentInputs.applying(state, clientId: clientId, in: sessionId)
        guard next != sentInputs else { return }
        let itemId = clientId.uuidString.lowercased()
        let shown = state == .delivered && timelines[sessionId]?.holds(itemId: itemId) == true
        sentInputs = shown ? next.removing(clientId, from: sessionId) : next
    }

    /// Items received for `sessionId` take the chips of the messages they show (a reset
    /// only by id: it resends what may have matched already).
    func noteShown(_ items: [TimelineItem], in sessionId: String, reset: Bool) {
        let next = sentInputs.shown(by: items, in: sessionId, matchingText: !reset)
        if next != sentInputs {
            sentInputs = next
        }
    }

    /// After the sessions change: chips of sessions that ended (gone or done) go, and a
    /// session that no longer works has taken what it was given.
    func reconcileSentInputs() {
        let live = Set(sessions.filter { $0.status != .done }.map(\.id))
        var next = sentInputs.keeping(live.contains)
        for session in sessions where session.status != .working {
            next = next.settled(in: session.id)
        }
        if next != sentInputs {
            sentInputs = next
        }
    }
}

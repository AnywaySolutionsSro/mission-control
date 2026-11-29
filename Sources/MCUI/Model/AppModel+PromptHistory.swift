import Foundation
import MCProtocol

/// ↑ or ↓ at the composer's first or last line (spec §8a.3).
public enum PromptRecall: Equatable, Sendable {
    case previous, next
}

/// Each session's prompt history for ↑ / ↓ (`PromptHistory`), local like the drafts.
///
/// - Every prompt sent from the composer is recorded as typed: plain text, a message sent
///   with attachments (without the host paths added for them), and a command Octopod ran
///   itself. Sending a recalled prompt gives back the draft parked by the first ↑.
/// - While the `@` picker is open over the session, ↑ / ↓ are the picker's: no recall.
/// - While the composer shows a recalled prompt unchanged, ↑ / ↓ keep walking the history
///   wherever the caret is, and the `/` list stays closed for it (`isShowingRecalled`).
extension AppModel {
    public func promptHistory(for sessionId: String) -> PromptHistory {
        promptHistories[sessionId] ?? PromptHistory()
    }

    /// The previous or next prompt of this session replaces the draft, caret at its end;
    /// past the newest, the parked draft comes back. Closes another session's picker and its
    /// search. False (the key does what it would otherwise) when there is nothing further
    /// that way, or the session's `@` picker is open.
    @discardableResult
    public func recallPrompt(_ step: PromptRecall, in sessionId: String) -> Bool {
        guard isLiveSession(sessionId), mentionPicker?.sessionId != sessionId else { return false }
        let history = promptHistory(for: sessionId)
        let recalled = step == .previous ? history.previous(draft: composerDraft(for: sessionId)) : history.next()
        guard let (next, text) = recalled else { return false }
        closeMentionPicker()
        promptHistories[sessionId] = next
        setComposerDraft(text, for: sessionId)
        composerCaret = nil
        composerCaretRequest &+= 1
        return true
    }

    /// The composer of `sessionId` shows `text`, a recalled prompt the user has not edited.
    /// Reads no observed state.
    public func isShowingRecalled(_ text: String, in sessionId: String) -> Bool {
        promptHistories[sessionId]?.recalledText == text
    }

    /// `text` was sent from the composer: it joins the history, and a draft parked by ↑
    /// comes back into the emptied composer.
    func recordSent(_ text: String, in sessionId: String) {
        let history = promptHistory(for: sessionId)
        promptHistories[sessionId] = history.recording(text)
        guard let parked = history.parked, !parked.isEmpty, composerDraft(for: sessionId).isEmpty else { return }
        setComposerDraft(parked, for: sessionId)
        composerCaret = nil
        composerCaretRequest &+= 1
    }

    /// The conversation's user messages go in front of the session's history, once.
    func seedPromptHistory(from items: [TimelineItem], in sessionId: String) {
        guard isLiveSession(sessionId) else { return }
        promptHistories[sessionId] = promptHistory(for: sessionId).seeded(from: items)
    }
}

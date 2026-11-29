import AppKit
import Foundation
import MCProtocol
import Observation
import SwiftUI
import Testing
@testable import MCUI

/// The composer is local and instant (spec §8a.1, §8a.3, §8a.4 rule 3, §8a.7): typing
/// touches only the composer, ↑ / ↓ walk the session's prompts, and every session keeps
/// its draft, caret and selection.
@MainActor
struct ComposerIsolationTests {
    /// A working Codex session and an idle Claude one (`Fixtures.sessions`).
    static let working = "s-9b10"
    static let other = "s-c04e"
    let sent = SentMessages()
    let clock = TestClock()

    /// Connected, showing `working` with its conversation watched and answered.
    func makeModel() -> AppModel {
        let (sent, clock) = (sent, clock)
        let model = AppModel(now: clock.date, clock: { clock.date })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.show(.sessions)
        model.select(session: Self.working)
        model.apply(.timeline(sessionId: Self.working, items: TimelineFixtures.short, reset: true))
        return model
    }

    func send(_ text: String, on model: AppModel) throws -> UUID {
        model.setComposerDraft(text, for: Self.working)
        model.sendComposer()
        return try #require(sent.all.last?.sentClientId)
    }

    func rows(_ model: AppModel) -> [TimelineRow] {
        model.timelines[Self.working]?.visibleRows ?? []
    }

    /// What the editor does for one typed character: the text, the caret, the caret report.
    func type(_ character: Character, in sessionId: String, on model: AppModel) {
        let text = model.composerDraft(for: sessionId) + String(character)
        let caret = (text as NSString).length
        model.setComposerDraft(text, for: sessionId)
        model.setDraftSelection(caret..<caret, for: sessionId)
        model.composerCaretMoved(sessionId: sessionId, text: text, caret: caret)
    }

    // MARK: Typing

    @Test func typingTouchesOnlyTheComposer() {
        let model = makeModel()
        let before = sent.all.count
        let probe = InvalidationProbe(model, sessions: [Self.working, Self.other])
        for character in "hello world" {
            type(character, in: Self.working, on: model)
        }
        #expect(probe.changed == [.draft(Self.working), .drafts])
        #expect(sent.all.count == before)
        #expect(model.draft(for: Self.working).selection == 11..<11)
    }

    /// Moving the caret notifies nobody: the editor already shows it.
    @Test func movingTheCaretTouchesNothing() {
        let model = makeModel()
        model.setComposerDraft("hello", for: Self.working)
        let probe = InvalidationProbe(model, sessions: [Self.working])
        model.setDraftSelection(1..<3, for: Self.working)
        #expect(probe.changed.isEmpty)
        #expect(model.storedSelection(for: Self.working) == 1..<3)
    }

    /// A whole draft set again with only its selection changed notifies nobody either.
    @Test func aDraftThatChangesOnlyItsSelectionTouchesNothing() {
        let model = makeModel()
        model.setDraft(Draft(text: "hello", selection: 0..<0, mentions: []), for: Self.working)
        let probe = InvalidationProbe(model, sessions: [Self.working])
        model.setDraft(Draft(text: "hello", selection: 2..<4, mentions: []), for: Self.working)
        #expect(probe.changed.isEmpty)
        #expect(model.draft(for: Self.working).selection == 2..<4)
    }

    // MARK: History

    @Test func upRecallsAndDownReturnsToTheDraft() throws {
        let model = makeModel()
        _ = try send("one", on: model)
        _ = try send("two", on: model)
        model.setComposerDraft("unsent", for: Self.working)
        let request = model.composerCaretRequest
        #expect(model.recallPrompt(.previous, in: Self.working))
        #expect(model.composerDraft(for: Self.working) == "two")
        // The caret goes to the end of the recalled prompt.
        #expect(model.composerCaretRequest == request &+ 1)
        #expect(model.composerCaret == nil)
        #expect(model.recallPrompt(.previous, in: Self.working))
        #expect(model.composerDraft(for: Self.working) == "one")
        // The conversation's own message, seeded when it was first shown.
        #expect(model.recallPrompt(.previous, in: Self.working))
        #expect(model.composerDraft(for: Self.working) == TimelineFixtures.short.compactMap { item -> String? in
            if case .userMessage(let text) = item.kind { return text }
            return nil
        }.last)
        #expect(!model.recallPrompt(.previous, in: Self.working))
        #expect(model.recallPrompt(.next, in: Self.working))
        #expect(model.recallPrompt(.next, in: Self.working))
        #expect(model.recallPrompt(.next, in: Self.working))
        #expect(model.composerDraft(for: Self.working) == "unsent")
        #expect(!model.recallPrompt(.next, in: Self.working))
    }

    @Test func historyIsPerSessionAndBounded() throws {
        let model = makeModel()
        for index in 0...PromptHistory.limit {
            _ = try send("prompt \(index)", on: model)
        }
        let history = model.promptHistory(for: Self.working)
        #expect(history.entries.count == PromptHistory.limit)
        #expect(!history.entries.contains("prompt 0"))
        #expect(model.promptHistory(for: Self.other).entries.isEmpty)
        #expect(!model.recallPrompt(.previous, in: Self.other))
        #expect(!model.recallPrompt(.previous, in: "s-gone"))
    }

    // MARK: Drafts

    @Test func switchingRestoresDraftCaretAndSelection() {
        let model = makeModel()
        let draft = Draft(text: "half a thought", selection: 5..<9, mentions: [])
        model.setDraft(draft, for: Self.working)
        model.select(session: Self.other)
        model.setComposerDraft("elsewhere", for: Self.other)
        model.select(session: Self.working)
        // Switching focuses that session's composer (spec §8a.4, rule 3).
        #expect(model.focus.current == .composer(sessionId: Self.working))
        #expect(model.isComposerFocused)
        #expect(model.draft(for: Self.working) == draft)
        #expect(model.storedSelection(for: Self.working) == 5..<9)
        #expect(model.composerDraft(for: Self.other) == "elsewhere")
    }

    @Test func draftsAndHistoriesOfRemovedSessionsAreDropped() throws {
        let model = makeModel()
        _ = try send("one", on: model)
        model.setDraft(Draft(text: "left", selection: 2..<4, mentions: []), for: Self.working)
        model.setDraft(Draft(text: "gone", selection: 0..<0, mentions: []), for: "s-gone")
        #expect(model.draft(for: "s-gone") == .empty)
        let rest = Fixtures.sessions.filter { $0.id != Self.working }
        model.apply(.event(seq: 2, .snapshot(sessions: rest, pending: [])))
        #expect(model.draft(for: Self.working) == .empty)
        #expect(model.promptHistory(for: Self.working).entries.isEmpty)
    }

    @Test func theWholeDraftMapsStayInStep() {
        let model = makeModel()
        let file = Mention(kind: .file, name: "README.md", path: "README.md")
        model.composerDrafts = [Self.working: "a", Self.other: "b"]
        model.composerMentions = [Self.other: [file]]
        #expect(model.draft(for: Self.other) == Draft(text: "b", selection: 0..<0, mentions: [file]))
        model.composerDrafts[Self.working] = nil
        #expect(model.composerDrafts == [Self.other: "b"])
        model.composerMentions = [:]
        #expect(model.composerMentions.isEmpty)
        #expect(model.draft(for: Self.other).text == "b")
    }
}

/// The editor's side: the caret and selection go in when it appears and out as they move,

extension ComposerIsolationTests {
    /// A conversation kept from before the link dropped seeds the history too.
    @Test func aRestoredConversationSeedsTheHistory() {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        let item = TimelineItem(id: "u1", at: Fixtures.now, kind: .userMessage(text: "kept from before"))
        model.restoreTimeline(sessionId: Self.other, items: [item])
        #expect(model.recallPrompt(.previous, in: Self.other))
        #expect(model.composerDraft(for: Self.other) == "kept from before")
    }
}

extension ComposerIsolationTests {
    // MARK: Recall rules

    /// The `@` picker owns ↑ / ↓ while it is open over the session, whatever it lists.
    @Test func noRecallWhileThePickerIsOpen() throws {
        let model = makeModel()
        _ = try send("earlier", on: model)
        model.setComposerDraft("see @", for: Self.working)
        model.composerCaretMoved(sessionId: Self.working, text: "see @", caret: 5)
        #expect(model.mentionPicker != nil)
        #expect(!model.recallPrompt(.previous, in: Self.working))
        #expect(model.composerDraft(for: Self.working) == "see @")
        // The composer gives the editor no recall while it is open.
        let composer = Composer(
            text: .constant("see @"), isFocused: .constant(true), agent: .claude, permissionMode: .rules,
            mentions: MentionActions(model: model, sessionId: Self.working),
            draftKeeping: DraftKeeping(model: model, sessionId: Self.working), onSend: {})
        #expect(composer.recallHandler == nil)
        model.closeMentionPicker()
        let closed = Composer(
            text: .constant("see"), isFocused: .constant(true), agent: .claude, permissionMode: .rules,
            mentions: MentionActions(model: model, sessionId: Self.working),
            draftKeeping: DraftKeeping(model: model, sessionId: Self.working), onSend: {})
        #expect(closed.recallHandler?(.previous) == true)
        #expect(model.composerDraft(for: Self.working) == "earlier")
    }

    /// A recalled `/command` opens no list, so ↑ / ↓ keep walking; typing opens it again.
    @Test func aRecalledSlashCommandKeepsWalkingTheHistory() throws {
        let model = makeModel()
        _ = try send("/compact", on: model)
        _ = try send("newest", on: model)
        #expect(model.recallPrompt(.previous, in: Self.working))
        #expect(model.recallPrompt(.previous, in: Self.working))
        #expect(model.composerDraft(for: Self.working) == "/compact")
        #expect(model.isShowingRecalled("/compact", in: Self.working))
        let keeping = DraftKeeping(model: model, sessionId: Self.working)
        let recalled = Composer(
            text: .constant("/compact"), isFocused: .constant(true), agent: .claude, permissionMode: .rules,
            draftKeeping: keeping, onSend: {})
        #expect(recalled.listing.rows.isEmpty)
        // Typed: the recall ends and the list is back.
        model.setComposerDraft("/compac", for: Self.working)
        #expect(!model.isShowingRecalled("/compac", in: Self.working))
        let typed = Composer(
            text: .constant("/compac"), isFocused: .constant(true), agent: .claude, permissionMode: .rules,
            draftKeeping: keeping, onSend: {})
        #expect(!typed.listing.rows.isEmpty)
    }

    /// Sending a recalled prompt gives back the draft the first ↑ parked.
    @Test func sendingARecalledPromptBringsTheParkedDraftBack() throws {
        let model = makeModel()
        _ = try send("run the tests", on: model)
        model.setComposerDraft("half typed", for: Self.working)
        #expect(model.recallPrompt(.previous, in: Self.working))
        model.sendComposer()
        #expect(sent.all.last?.withoutClientId == .sendText(sessionId: Self.working, text: "run the tests"))
        #expect(model.composerDraft(for: Self.working) == "half typed")
        #expect(!model.promptHistory(for: Self.working).isRecalling)
    }

    /// Editing a recalled prompt ends the recall: ↓ no longer replaces the edit.
    @Test func editingARecalledPromptEndsTheRecall() throws {
        let model = makeModel()
        _ = try send("one", on: model)
        _ = try send("two", on: model)
        #expect(model.recallPrompt(.previous, in: Self.working))
        model.setComposerDraft("two!", for: Self.working)
        #expect(!model.recallPrompt(.next, in: Self.working))
        #expect(model.composerDraft(for: Self.working) == "two!")
    }

    /// A message sent with attachments is recorded as typed, without the host paths; a
    /// command Octopod ran is recorded, one still waiting for its argument is not.
    @Test func everyKindOfSendIsRecordedAsTyped() {
        let model = makeModel()
        model.finishAttachmentSend(Self.working, draft: "look at this ", paths: ["/studio/att/x.png"])
        #expect(model.promptHistory(for: Self.working).entries.last == "look at this")
        let commands = CommandModelTests().makeModel()
        let id = CommandModelTests.id
        commands.setComposerDraft("/context", for: id)
        commands.sendComposer()
        #expect(commands.promptHistory(for: id).entries == ["/context"])
        // Asked for its argument, it has not run: the draft stays, nothing is recorded.
        commands.setComposerDraft("/add-dir", for: id)
        commands.sendComposer()
        #expect(commands.composerDraft(for: id) == "/add-dir")
        #expect(commands.promptHistory(for: id).entries == ["/context"])
    }
}

extension ComposerIsolationTests {
    /// An edit of a recalled prompt is parked by the next ↑ and comes back with ↓.
    @Test func anEditedRecallIsParkedNotLost() throws {
        let model = makeModel()
        _ = try send("one", on: model)
        _ = try send("two", on: model)
        #expect(model.recallPrompt(.previous, in: Self.working))
        model.setComposerDraft("two, edited", for: Self.working)
        #expect(model.recallPrompt(.previous, in: Self.working))
        #expect(model.composerDraft(for: Self.working) == "two")
        #expect(model.recallPrompt(.next, in: Self.working))
        #expect(model.composerDraft(for: Self.working) == "two, edited")
    }
}


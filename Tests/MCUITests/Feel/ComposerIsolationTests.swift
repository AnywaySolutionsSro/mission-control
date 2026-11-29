import AppKit
import Foundation
import MCProtocol
import Observation
import SwiftUI
import Testing
@testable import MCUI

/// Which of the model's observed surfaces changed since the probe was made: each surface is
/// read once under observation tracking, and the first change of it is noted.
@MainActor
final class InvalidationProbe {
    enum Surface: Hashable {
        case draft(String), timeline(String)
        case sessions, sentInputs, drafts, mentions, caretRequest, picker, selection, cards
    }

    private(set) var changed: Set<Surface> = []

    init(_ model: AppModel, sessions: [String]) {
        let surfaces: [Surface] = sessions.flatMap { [Surface.draft($0), .timeline($0)] }
            + [.sessions, .sentInputs, .drafts, .mentions, .caretRequest, .picker, .selection, .cards]
        for surface in surfaces {
            withObservationTracking {
                Self.read(surface, of: model)
            } onChange: { [weak self] in
                MainActor.assumeIsolated { _ = self?.changed.insert(surface) }
            }
        }
    }

    private static func read(_ surface: Surface, of model: AppModel) {
        switch surface {
        case .draft(let id): _ = model.draft(for: id)
        case .timeline(let id): _ = model.timelines[id]?.visibleRows
        case .sessions: _ = model.sessions
        case .sentInputs: _ = model.sentInputs
        case .drafts: _ = model.composerDrafts
        case .mentions: _ = model.composerMentions
        case .caretRequest: _ = model.composerCaretRequest
        case .picker: _ = model.mentionPicker
        case .selection: _ = model.selection
        case .cards: _ = model.cards
        }
    }
}

/// The composer is local and instant (spec §8a.1, §8a.3, §8a.4 rule 3, §8a.7): typing
/// touches only the composer, Return draws the bubble before the host answers, ↑ / ↓ walk
/// the session's prompts, and every session keeps its draft, caret and selection.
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

    // MARK: Echo

    @Test func theBubbleAppearsBeforeTheHostAnswers() throws {
        let model = makeModel()
        let before = sent.all.count
        let id = try send("also do this", on: model)
        #expect(rows(model).last == .user(id: id.uuidString.lowercased(), at: clock.date, text: "also do this"))
        // One message; nothing waited for.
        #expect(sent.all.count == before + 1)
        #expect(model.composerDraft(for: Self.working).isEmpty)
    }

    @Test func theHostsItemReplacesTheEchoInPlace() throws {
        let model = makeModel()
        let id = try send("also do this", on: model)
        let echoId = id.uuidString.lowercased()
        let hostTime = clock.date.addingTimeInterval(1)
        let host = TimelineItem(id: echoId, at: hostTime, kind: .userMessage(text: "also do this"))
        model.apply(.timeline(sessionId: Self.working, items: [host], reset: false))
        let store = try #require(model.timelines[Self.working])
        #expect(store.visibleRows.filter { $0.id == echoId } == [.user(id: echoId, at: hostTime, text: "also do this")])
        #expect(store.rowIdentityChanges == 0)
        #expect(!store.isLocal(echoId))
        #expect(model.pendingChips(for: Self.working).isEmpty)
    }

    /// A host that names the user's item its own way: the echo gives way to its row.
    @Test func aHostItemOfAnotherIdShowsTheMessageOnce() throws {
        let model = makeModel()
        _ = try send("also do this", on: model)
        let host = TimelineItem(id: "host-1", at: clock.date, kind: .userMessage(text: "also do this"))
        model.apply(.timeline(sessionId: Self.working, items: [host], reset: false))
        #expect(rows(model).filter { if case .user(_, _, "also do this") = $0 { true } else { false } }.map(\.id) == ["host-1"])
    }

    @Test func anEchoUnconfirmedForTwoSecondsSaysSo() throws {
        let model = makeModel()
        let id = try send("also do this", on: model)
        let echoId = id.uuidString.lowercased()
        #expect(model.pendingChips(for: Self.working).first { $0.input.itemId == echoId }?.phase == .fresh)
        clock.advance(2.1)
        model.tick()
        #expect(model.pendingChips(for: Self.working).first { $0.input.itemId == echoId }?.phase == .sending)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .dropped))
        let chip = try #require(model.pendingChips(for: Self.working).first { $0.input.itemId == echoId })
        #expect(chip.phase == .dropped && chip.offersSendAgain)
        #expect(PendingInputText.action(for: chip) == "Send again")
        // Sent again under a new id: the old echo goes, the new one is drawn last.
        model.sendAgain(id, sessionId: Self.working)
        let again = try #require(sent.all.last?.sentClientId)
        #expect(again != id)
        #expect(!rows(model).contains { $0.id == echoId })
        #expect(rows(model).last?.id == again.uuidString.lowercased())
    }

    /// Sent again under the same id (a confirming host), the echo stays where it is.
    @Test func sendingAgainUnderTheSameIdKeepsTheEcho() throws {
        let model = makeModel()
        let first = try send("first", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: first, state: .delivered))
        let id = try send("are you there", on: model)
        clock.advance(AppModel.unconfirmedAfter)
        model.tick()
        model.sendAgain(id, sessionId: Self.working)
        let store = try #require(model.timelines[Self.working])
        #expect(store.rowIdentityChanges == 0)
        #expect(store.visibleRows.last?.id == id.uuidString.lowercased())
    }

    @Test func aTakenBackMessageLeavesTheConversation() throws {
        let model = makeModel()
        let id = try send("never mind", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .queued))
        model.cancelSent(id, sessionId: Self.working)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .dropped))
        #expect(!rows(model).contains { $0.id == id.uuidString.lowercased() })
        #expect(model.composerDraft(for: Self.working) == "never mind")
    }

    /// The turn ends: a delivered message's echo goes with its chip.
    @Test func aSettledMessageLeavesNoEcho() throws {
        let model = makeModel()
        let id = try send("noted", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .delivered))
        let idle = try #require(Fixtures.sessions.first { $0.id == Self.working }).with(status: .waitingOnMe, lastActivity: Fixtures.now)
        model.apply(.event(seq: 2, .sessionUpdated(idle)))
        #expect(!rows(model).contains { $0.id == id.uuidString.lowercased() })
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
/// ↑ / ↓ at its edges recall prompts, and measuring a keystroke never re-wraps everything.
@MainActor
struct ComposerEditorKeepingTests {
    final class Reports {
        var text = ""
        var selections: [Range<Int>] = []
        var recalls: [PromptRecall] = []
        var recallAnswer = true
        var listTakesKeys = false
    }

    func coordinator(_ text: String, selection: Range<Int>? = nil, reports: Reports) -> ComposerEditorCoordinator {
        reports.text = text
        let editor = ComposerEditor(
            text: Binding(get: { reports.text }, set: { reports.text = $0 }), isFocused: .constant(false), onSubmit: {},
            onCommand: { _ in reports.listTakesKeys }, selection: selection,
            onSelection: { reports.selections.append($0) },
            onRecall: { step in
                reports.recalls.append(step)
                return reports.recallAnswer
            })
        return ComposerEditorCoordinator(parent: editor)
    }

    func press(_ selector: Selector, on coordinator: ComposerEditorCoordinator) -> Bool {
        coordinator.perform(selector, shift: false)
    }

    @Test func theDraftsSelectionIsRestoredWhenTheEditorAppears() {
        let reports = Reports()
        let coordinator = coordinator("half a thought", selection: 5..<9, reports: reports)
        #expect(coordinator.textView.selectedRange() == NSRange(location: 5, length: 4))
        // Restoring is not a move to report back.
        #expect(reports.selections.isEmpty)
        // Out of range: clamped to the text.
        let clamped = self.coordinator("short", selection: 3..<99, reports: Reports())
        #expect(clamped.textView.selectedRange() == NSRange(location: 3, length: 2))
        // None kept: the caret stays where AppKit puts it.
        #expect(self.coordinator("x", reports: Reports()).textView.string == "x")
    }

    @Test func everySelectionChangeIsReported() {
        let reports = Reports()
        let coordinator = coordinator("", reports: reports)
        coordinator.textView.insertText("hello", replacementRange: NSRange(location: 0, length: 0))
        #expect(reports.selections.last == 5..<5)
        coordinator.textView.setSelectedRange(NSRange(location: 1, length: 3))
        #expect(reports.selections.last == 1..<4)
        // The editor's own placement (a completion) is kept too.
        coordinator.place("/compact ")
        #expect(reports.selections.last == 9..<9)
    }

    @Test func upOnTheFirstLineAndDownOnTheLastRecall() {
        let reports = Reports()
        let coordinator = coordinator("one\ntwo", reports: reports)
        coordinator.textView.setSelectedRange(NSRange(location: 2, length: 0))
        #expect(press(#selector(NSResponder.moveUp(_:)), on: coordinator))
        // ↓ on the first of two lines moves the caret.
        #expect(!press(#selector(NSResponder.moveDown(_:)), on: coordinator))
        coordinator.textView.setSelectedRange(NSRange(location: 6, length: 0))
        #expect(!press(#selector(NSResponder.moveUp(_:)), on: coordinator))
        #expect(press(#selector(NSResponder.moveDown(_:)), on: coordinator))
        #expect(reports.recalls == [.previous, .next])
    }

    @Test func anEmptyComposerRecallsBothWays() {
        let reports = Reports()
        let coordinator = coordinator("", reports: reports)
        #expect(press(#selector(NSResponder.moveUp(_:)), on: coordinator))
        #expect(press(#selector(NSResponder.moveDown(_:)), on: coordinator))
        #expect(reports.recalls == [.previous, .next])
    }

    /// A selection, a list that takes the arrows, or no prompt that way: the key is not a recall.
    @Test func arrowsAreRecallsOnlyWhenNothingElseWantsThem() {
        let reports = Reports()
        let coordinator = coordinator("one", reports: reports)
        coordinator.textView.setSelectedRange(NSRange(location: 0, length: 2))
        #expect(!press(#selector(NSResponder.moveUp(_:)), on: coordinator))
        coordinator.textView.setSelectedRange(NSRange(location: 1, length: 0))
        coordinator.textView.setMarkedText(
            "k", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(!press(#selector(NSResponder.moveUp(_:)), on: coordinator))
        coordinator.textView.unmarkText()
        reports.listTakesKeys = true
        #expect(press(#selector(NSResponder.moveUp(_:)), on: coordinator))
        reports.listTakesKeys = false
        reports.recallAnswer = false
        #expect(!press(#selector(NSResponder.moveUp(_:)), on: coordinator))
        #expect(reports.recalls == [.previous])
    }

    @Test func aWrappedLineIsALine() {
        let reports = Reports()
        let coordinator = coordinator(String(repeating: "word ", count: 40), reports: reports)
        _ = ComposerTextView.fit(coordinator.textView, width: 120, lines: ComposerEditor.lines)
        coordinator.textView.setSelectedRange(NSRange(location: 199, length: 0))
        #expect(coordinator.textView.caretEdges()! == (first: false, last: true))
        coordinator.textView.setSelectedRange(NSRange(location: 1, length: 0))
        #expect(coordinator.textView.caretEdges()! == (first: true, last: false))
    }

    /// After a final line break the caret is on the empty last line.
    @Test func theLineAfterAFinalBreakIsTheLast() {
        let reports = Reports()
        let coordinator = coordinator("one\n", reports: reports)
        coordinator.textView.setSelectedRange(NSRange(location: 4, length: 0))
        #expect(coordinator.textView.caretEdges()! == (first: false, last: true))
        coordinator.textView.setSelectedRange(NSRange(location: 3, length: 0))
        #expect(coordinator.textView.caretEdges()! == (first: true, last: false))
    }

    /// Measuring after each key re-lays out only the edit: the whole text is wrapped again
    /// once per width, so a keystroke's cost does not grow with the draft.
    @Test func typingNeverRewrapsTheWholeDraft() {
        let reports = Reports()
        let coordinator = coordinator(String(repeating: "long draft ", count: 300), reports: reports)
        let textView = coordinator.textView
        let first = ComposerTextView.fit(textView, width: 400, lines: ComposerEditor.lines)
        #expect(textView.rewrapCount == 1)
        for character in "more words" {
            textView.insertText(String(character), replacementRange: textView.selectedRange())
            _ = ComposerTextView.fit(textView, width: 400, lines: ComposerEditor.lines)
        }
        #expect(textView.rewrapCount == 1)
        #expect(first == ComposerTextView.fittingHeight(of: textView, width: 400, lines: ComposerEditor.lines))
        // A new width wraps everything again, once.
        _ = ComposerTextView.fit(textView, width: 300, lines: ComposerEditor.lines)
        _ = ComposerTextView.fit(textView, width: 300, lines: ComposerEditor.lines)
        #expect(textView.rewrapCount == 2)
        // So does a width the scroll view gave it in between.
        textView.setFrameSize(CGSize(width: 250, height: textView.frame.height))
        _ = ComposerTextView.fit(textView, width: 300, lines: ComposerEditor.lines)
        #expect(textView.rewrapCount == 3)
    }

    @Test func draftKeepingActsOnItsOwnSession() {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        let id = ComposerIsolationTests.working
        model.setDraft(Draft(text: "abc", selection: 1..<2, mentions: []), for: id)
        let keeping = DraftKeeping(model: model, sessionId: id)
        #expect(keeping.selection == 1..<2)
        keeping.selectionMoved(3..<3)
        #expect(model.storedSelection(for: id) == 3..<3)
        #expect(!keeping.recall(.previous))
    }

    @Test func pendingChipsAreDrawnOnTheirEchoes() {
        let echoed = PendingChip(
            input: SentInput(id: Fixtures.id(1), text: "a", sentAt: Fixtures.now), phase: .fresh, offersSendAgain: false)
        let loose = PendingChip(
            input: SentInput(id: Fixtures.id(2), text: "b", sentAt: Fixtures.now), phase: .fresh, offersSendAgain: false)
        let rows: [TimelineRow] = [
            .assistant(id: "a1", at: Fixtures.now, text: "hi"),
            .user(id: echoed.input.itemId, at: Fixtures.now, text: "a"),
        ]
        #expect(ConversationList.echoChip(of: rows[1], in: [echoed, loose]) == echoed)
        #expect(ConversationList.echoChip(of: rows[0], in: [echoed]) == nil)
        #expect(ConversationList.echoChip(of: rows[1], in: []) == nil)
        #expect(ConversationList.unechoed([echoed, loose], rows: rows) == [loose])
        #expect(ConversationList.unechoed([], rows: rows).isEmpty)
    }
}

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

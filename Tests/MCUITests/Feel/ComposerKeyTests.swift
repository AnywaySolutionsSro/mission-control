import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Spec §8a.3 in the composer: Escape, Esc Esc, Tab, ⇧⇥ and the arrows go through the key
/// router, and none of them moves focus out of the composer.
@MainActor
struct ComposerKeyTests {
    static let working = ApprovalFocusTests.working
    static let idle = ApprovalFocusTests.idle

    let sent = SentMessages()
    let clock = TestClock()

    static let conversation: [TimelineItem] = [
        TimelineFixtures.user("u-1", 0, "Run the crawl"),
        TimelineFixtures.assistant("a-1", 4, "Done."),
        TimelineFixtures.user("u-2", 8, "Now fix the worst page"),
        TimelineFixtures.assistant("a-2", 12, "Fixed."),
    ]

    func makeModel(showing: String = idle, items: [TimelineItem] = conversation) -> AppModel {
        let (sent, clock) = (sent, clock)
        let model = AppModel(now: clock.date, clock: { clock.date })
        model.onSend = { message in
            switch message {
            case .watchTimeline, .unwatchTimeline: break
            default: sent.record(message)
            }
        }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.show(.sessions)
        model.select(session: showing)
        model.apply(.timeline(sessionId: showing, items: items, reset: true))
        return model
    }

    var interrupts: [ClientMessage] {
        sent.all.filter { if case .interrupt = $0 { true } else { false } }
    }

    var commands: [SessionCommand] {
        sent.all.compactMap { if case .runCommand(_, let command, _) = $0 { command } else { nil } }
    }

    // MARK: Escape

    @Test func escapeInterruptsARunningTurnAndKeepsTheComposer() {
        let model = makeModel(showing: Self.working)
        #expect(model.composerKey(.cancel))
        #expect(interrupts == [.interrupt(sessionId: Self.working)])
        #expect(model.isComposerFocused)
        #expect(model.focus.current == .composer(sessionId: Self.working))
    }

    @Test func escapeWhileIdleDoesNothingAndKeepsTheComposer() {
        let model = makeModel()
        model.setComposerDraft("draft", for: Self.idle)
        #expect(model.composerKey(.cancel))
        #expect(sent.all.isEmpty)
        #expect(model.isComposerFocused)
        #expect(model.composerDraft == "draft")
        // A second one does nothing either: the composer is not empty.
        #expect(model.composerKey(.cancel))
        #expect(model.rewind == nil)
    }

    @Test func escapeClosesWhatIsOpenBeforeItInterrupts() {
        let model = makeModel(showing: Self.working)
        model.requestEndSelected()
        #expect(model.keyContext.canCancel)
        #expect(model.composerKey(.cancel))
        #expect(model.endingSessionId == nil)
        #expect(interrupts.isEmpty)
        #expect(model.composerKey(.cancel))
        #expect(interrupts.count == 1)
    }

    @Test func theEditorsReportIsNotWaitedFor() {
        let model = makeModel(showing: Self.working)
        // The text view has the keyboard a moment before its report reaches the model.
        model.isComposerFocused = false
        #expect(model.composerKey(.cancel))
        #expect(model.isComposerFocused)
        #expect(interrupts.count == 1)
    }

    // MARK: Esc Esc

    @Test func doubleEscapeOpensRewindAtTheLastUserMessage() throws {
        let model = makeModel()
        #expect(model.composerKey(.cancel))
        #expect(model.rewind == nil)
        clock.advance(0.3)
        #expect(model.composerKey(.cancel))
        let request = try #require(model.rewind)
        #expect(request.itemId == "u-2")
        #expect(request.kind == .conversation)
        #expect(model.focus.current == .transient(.rewind))
        // ↑ picks the message before, and stops at the first; ↓ comes back and stops at the last.
        #expect(model.composerKey(.up))
        #expect(model.rewind?.itemId == "u-1")
        #expect(model.composerKey(.up))
        #expect(model.rewind?.itemId == "u-1")
        #expect(model.composerKey(.down))
        #expect(model.composerKey(.down))
        #expect(model.rewind?.itemId == "u-2")
        #expect(commands.isEmpty)
        // Return confirms: three chords in all (Esc, Esc, Return).
        #expect(model.composerKey(.submit))
        #expect(commands == [.rewindConversation(itemId: "u-2")])
        #expect(model.rewind == nil)
        #expect(model.focus.current == .composer(sessionId: Self.idle))
        #expect(model.isComposerFocused)
    }

    @Test func escapeCancelsTheRewindQuestion() {
        let model = makeModel()
        _ = model.composerKey(.cancel)
        clock.advance(0.2)
        _ = model.composerKey(.cancel)
        #expect(model.rewind != nil)
        #expect(model.cancellable == .rewind)
        #expect(model.composerKey(.cancel))
        #expect(model.rewind == nil)
        #expect(model.focus.current == .composer(sessionId: Self.idle))
        #expect(commands.isEmpty)
        // That Escape closed something: the next one is a first press again.
        clock.advance(0.1)
        #expect(model.composerKey(.cancel))
        #expect(model.rewind == nil)
    }

    @Test func aSlowSecondEscapeIsNotADoublePress() {
        let model = makeModel()
        _ = model.composerKey(.cancel)
        clock.advance(KeyRouter.doubleEscape + 0.1)
        #expect(model.composerKey(.cancel))
        #expect(model.rewind == nil)
        #expect(model.focus.current == .composer(sessionId: Self.idle))
    }

    @Test func rewindNeedsAUserMessageAndAnIdleSession() {
        let empty = makeModel(items: [])
        _ = empty.composerKey(.cancel)
        clock.advance(0.1)
        #expect(empty.composerKey(.cancel))
        #expect(empty.rewind == nil)
        #expect(!empty.perform(.openRewind))
        #expect(!empty.perform(.confirm))
        #expect(!empty.moveRewind(by: 1))
        // A turn runs: the question is refused, and the keys are not taken.
        let busy = makeModel(showing: Self.working)
        #expect(!busy.perform(.openRewind))
        #expect(busy.rewind == nil)
        busy.show(.decided)
        #expect(!busy.perform(.openRewind))
    }

    @Test func aRewindAskedFromTheMenuKeepsTheArrowsForTheCaret() {
        let model = makeModel()
        model.rewindConversation(to: "u-2", sessionId: Self.idle)
        model.reconcileFocus()
        #expect(model.focus.current == .composer(sessionId: Self.idle))
        #expect(!model.composerKey(.up))
        #expect(model.rewind?.itemId == "u-2")
        #expect(!model.composerKey(.submit))
        // Escape still closes it.
        #expect(model.composerKey(.cancel))
        #expect(model.rewind == nil)
    }

    @Test func aQuestionTheConversationMovedPastGivesTheKeysBack() {
        let model = makeModel()
        _ = model.composerKey(.cancel)
        clock.advance(0.1)
        _ = model.composerKey(.cancel)
        #expect(model.focus.current == .transient(.rewind))
        model.apply(.timeline(
            sessionId: Self.idle, items: [TimelineFixtures.user("u-3", 20, "One more thing")], reset: false))
        #expect(model.rewind == nil)
        model.reconcileFocus()
        #expect(model.focus.current == .composer(sessionId: Self.idle))
        #expect(!model.moveRewind(by: -1))
    }

    // MARK: Tab, ⇧⇥, arrows

    @Test func tabNeverLeavesTheComposer() {
        let model = makeModel()
        #expect(model.composerKey(.next))
        #expect(model.isComposerFocused)
        #expect(sent.all.isEmpty)
    }

    @Test func shiftTabCyclesTheModeThroughTheRouter() {
        let model = makeModel(showing: ModeCycleTests.id)
        // No modes to cycle yet: the key is still taken.
        #expect(model.composerKey(.previous))
        #expect(sent.all.isEmpty)
        model.apply(.sessionCatalog(ModeCycleTests.catalog([.rules, .acceptEdits])))
        #expect(model.composerKey(.previous))
        #expect(sent.all.contains { if case .setSessionMode(_, .acceptEdits, _) = $0 { true } else { false } })
        model.show(.decided)
        #expect(!model.perform(.cycleMode))
    }

    @Test func escapeDismissesAllowEverythingBeforeAnythingElse() {
        let model = makeModel(showing: ModeCycleTests.id)
        model.apply(.sessionCatalog(ModeCycleTests.catalog([.rules, .bypass])))
        #expect(model.composerKey(.previous))
        #expect(model.pendingBypassConfirmation == ModeCycleTests.id)
        #expect(model.cancellable == .bypass)
        #expect(model.composerKey(.cancel))
        #expect(model.pendingBypassConfirmation == nil)
        #expect(sent.all.allSatisfy { if case .setSessionMode = $0 { false } else { true } })
        #expect(interrupts.isEmpty)
    }

    @Test func theArrowsMoveTheCaretUntilThePromptHistoryTakesThem() {
        let model = makeModel()
        #expect(!model.composerKey(.up))
        #expect(!model.composerKey(.down))
        #expect(!model.composerKey(.newline))
        // Return with nothing to confirm is the editor's: it sends.
        #expect(!model.composerKey(.submit))
    }

    @Test func tabAcceptsTheHighlightedMention() {
        let model = MentionModelTests().makeModel()
        let id = MentionModelTests.id
        model.setComposerDraft("ask @pla", for: id)
        model.composerCaretMoved(sessionId: id, text: "ask @pla", caret: 8)
        #expect(model.mentionPicker != nil)
        model.reconcileFocus()
        #expect(model.focus.current == .transient(.completion))
        #expect(model.keyContext.completionOpen)
        #expect(model.handle(.tab))
        #expect(model.composerDraft(for: id).hasPrefix("ask @planner"))
        model.reconcileFocus()
        #expect(model.focus.current == .composer(sessionId: id))
    }

    // MARK: The caret

    @Test func theRouterKnowsWhichEdgeTheCaretIsOn() {
        let model = makeModel()
        let text = "one\ntwo\nthree"
        model.setComposerDraft(text, for: Self.idle)
        // Never reported: at the end, so not on the first line of three.
        #expect(model.keyContext.caretAtEnd)
        #expect(model.keyContext.caretOnLastLine)
        #expect(!model.keyContext.caretOnFirstLine)
        model.noteComposerCaret(sessionId: Self.idle, text: text, caret: 2)
        #expect(model.keyContext.caretOnFirstLine)
        #expect(!model.keyContext.caretOnLastLine)
        #expect(!model.keyContext.caretAtEnd)
        model.noteComposerCaret(sessionId: Self.idle, text: text, caret: 5)
        #expect(!model.keyContext.caretOnFirstLine)
        #expect(!model.keyContext.caretOnLastLine)
        model.noteComposerCaret(sessionId: Self.idle, text: text, caret: text.utf16.count)
        #expect(model.keyContext.caretOnLastLine)
        #expect(model.keyContext.caretAtEnd)
        #expect(!model.keyContext.draftIsEmpty)
    }

    @Test func aSelectionAStaleReportOrABadOffsetIsOnNoEdge() {
        let model = makeModel()
        model.setComposerDraft("one", for: Self.idle)
        for caret in [nil, 99, -1] as [Int?] {
            model.noteComposerCaret(sessionId: Self.idle, text: "one", caret: caret)
            #expect(!model.keyContext.caretOnFirstLine)
            #expect(!model.keyContext.caretAtEnd)
        }
        model.noteComposerCaret(sessionId: Self.idle, text: "another text", caret: 1)
        #expect(!model.keyContext.caretOnLastLine)
        // Another session's caret says nothing about this one.
        model.noteComposerCaret(sessionId: Self.working, text: "one", caret: 0)
        #expect(model.keyContext.caretAtEnd)
        // An emoji is two UTF-16 units: the end is after both.
        model.setComposerDraft("🙂", for: Self.idle)
        model.noteComposerCaret(sessionId: Self.idle, text: "🙂", caret: 2)
        #expect(model.keyContext.caretAtEnd)
    }

    // MARK: The composer view

    @Test func theComposerOffersItsKeysToTheRouterAfterItsOwnLists() {
        let box = ComposerBox()
        var offered: [EditorCommand] = []
        func composer(disabledReason: String? = nil) -> Composer {
            Composer(
                text: Binding(get: { box.text }, set: { box.text = $0 }),
                isFocused: Binding(get: { box.focused }, set: { box.focused = $0 }),
                agent: .claude, permissionMode: .rules, disabledReason: disabledReason,
                onKey: { command in
                    offered.append(command)
                    return command == .cancel
                },
                onSend: {})
        }
        #expect(composer().handleKey(.cancel))
        #expect(!composer().handleKey(.up))
        #expect(offered == [.cancel, .up])
        // An open `/` list takes its keys first.
        box.text = "/co"
        #expect(composer().handleKey(.down))
        #expect(offered == [.cancel, .up])
        // A composer that is off offers nothing: ⇧⇥ is still swallowed, the rest falls through.
        box.text = ""
        #expect(composer(disabledReason: Composer.disconnected).handleKey(.previous))
        #expect(!composer(disabledReason: Composer.disconnected).handleKey(.cancel))
        #expect(offered == [.cancel, .up])
    }

    // MARK: VoiceOver (rule 7)

    @Test func voiceOverReadsTheSessionInItsOrder() {
        #expect(SessionRegion.allCases == [.header, .banners, .conversation, .approval, .composer])
        let priorities = SessionRegion.allCases.map(\.sortPriority)
        #expect(priorities == priorities.sorted(by: >))
        #expect(Set(priorities).count == priorities.count)
    }
}

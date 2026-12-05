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
        sent.all.compactMap { if case .runCommand(_, let command, _, _) = $0 { command } else { nil } }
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

    /// Typing closes the question, so its Return never lands on a draft; and Return confirms
    /// only with an empty composer.
    @Test func typingClosesTheRewindQuestion() {
        let model = makeModel()
        _ = model.composerKey(.cancel)
        clock.advance(0.2)
        _ = model.composerKey(.cancel)
        #expect(model.focus.current == .transient(.rewind))
        model.typed("w", in: Self.idle)
        #expect(model.rewind == nil)
        #expect(model.focus.current == .composer(sessionId: Self.idle))
        // Return is the editor's again: it sends the draft, never a rewind.
        #expect(!model.composerKey(.submit))
        #expect(commands.isEmpty)
        // A draft that got there without typing (a paste the model set) blocks the confirm too.
        model.setComposerDraft("", for: Self.idle)
        clock.advance(5)
        _ = model.composerKey(.cancel)
        clock.advance(0.2)
        _ = model.composerKey(.cancel)
        #expect(model.focus.current == .transient(.rewind))
        model.setComposerDraft("pasted", for: Self.idle)
        #expect(!model.composerKey(.submit))
        #expect(commands.isEmpty)
        // Typing in another session's composer (a late report) closes nothing here.
        model.typed("x", in: Self.working)
        #expect(model.rewind != nil)
    }

    /// A held Escape closes or interrupts once: its repeats never reach the router, so they
    /// cannot count as Esc Esc.
    @Test func aRepeatingEscapeIsIgnored() {
        let model = makeModel()
        var offered: [EditorCommand] = []
        let coordinator = ComposerEditorCoordinator(parent: ComposerEditor(
            text: .constant(""), isFocused: .constant(true), onSubmit: {},
            onCommand: { command in
                offered.append(command)
                return model.composerKey(command)
            }))
        let escape = #selector(NSResponder.cancelOperation(_:))
        #expect(coordinator.perform(escape, shift: false))
        coordinator.textView.keyIsRepeat = true
        clock.advance(0.2)
        #expect(coordinator.perform(escape, shift: false))
        #expect(coordinator.perform(escape, shift: false))
        coordinator.textView.keyIsRepeat = false
        #expect(offered == [.cancel])
        #expect(model.rewind == nil)
        // The palette's field ignores a repeating Escape too.
        var closed = 0
        let actions = PaletteFieldActions(onChange: { _ in }, onSubmit: {}, onCancel: { closed += 1 }, onMove: { _ in }, onEnd: {})
        #expect(PaletteKeys.perform(escape, actions: actions, isEmpty: true, isRepeat: true))
        #expect(closed == 0)
        #expect(PaletteKeys.perform(escape, actions: actions, isEmpty: true, isRepeat: false))
        #expect(closed == 1)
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

    /// Tab moves the keyboard to "Allow everything?"; there Return confirms.
    @Test func tabThenReturnConfirmsAllowEverything() {
        let model = makeModel(showing: ModeCycleTests.id)
        model.apply(.sessionCatalog(ModeCycleTests.catalog([.rules, .bypass])))
        #expect(model.composerKey(.previous))
        #expect(model.pendingBypassConfirmation == ModeCycleTests.id)
        #expect(!model.isBypassBarFocused)
        // Return in the composer still sends the draft: it never confirms from there.
        #expect(!model.composerKey(.submit))
        #expect(model.pendingBypassConfirmation != nil)
        #expect(model.composerKey(.next))
        #expect(model.isBypassBarFocused)
        #expect(model.focus.current == .transient(.sheet(FocusSheet.bypass)))
        #expect(BypassConfirmBar.key(.confirm, focused: true) == "↩")
        #expect(BypassConfirmBar.key(.cancel, focused: true) == "esc")
        #expect(BypassConfirmBar.key(.confirm, focused: false) == nil)
        // Tab again goes back to the composer; the question stays.
        #expect(model.composerKey(.next))
        #expect(!model.isBypassBarFocused)
        #expect(model.focus.current == .composer(sessionId: ModeCycleTests.id))
        #expect(model.pendingBypassConfirmation != nil)
        #expect(model.composerKey(.next))
        #expect(model.composerKey(.submit))
        #expect(model.pendingBypassConfirmation == nil)
        #expect(sent.all.contains { if case .setSessionMode(_, .bypass, _) = $0 { true } else { false } })
        #expect(model.focus.current == .composer(sessionId: ModeCycleTests.id))
        #expect(!model.isBypassBarFocused)
    }

    /// Typing after Tab takes the keyboard back to the composer: the Return that follows is
    /// the draft's, never a yes.
    @Test func typingAfterTabLeavesTheBarAndReturnConfirmsNothing() {
        let model = makeModel(showing: ModeCycleTests.id)
        model.apply(.sessionCatalog(ModeCycleTests.catalog([.rules, .bypass])))
        #expect(model.composerKey(.previous))
        #expect(model.composerKey(.next))
        #expect(model.isBypassBarFocused)
        model.typed("r", in: ModeCycleTests.id)
        #expect(!model.focusState.bypassFocused)
        #expect(!model.isBypassBarFocused)
        #expect(model.focus.current == .composer(sessionId: ModeCycleTests.id))
        // Return is the editor's again (it sends the draft); the question still asks.
        #expect(!model.composerKey(.submit))
        #expect(model.pendingBypassConfirmation == ModeCycleTests.id)
        #expect(sent.all.allSatisfy { if case .setSessionMode = $0 { false } else { true } })
        // Typing in another session's composer leaves a focused bar alone.
        model.setComposerDraft("", for: ModeCycleTests.id)
        #expect(model.composerKey(.next))
        model.typed("x", in: Self.idle)
        #expect(model.isBypassBarFocused)
    }

    /// A draft already in the composer before Tab: Return on the bar sends nothing and
    /// confirms nothing.
    @Test func returnOnTheBarWithADraftSendsAndConfirmsNothing() {
        let model = makeModel(showing: ModeCycleTests.id)
        model.apply(.sessionCatalog(ModeCycleTests.catalog([.rules, .bypass])))
        model.setComposerDraft("rm -rf build", for: ModeCycleTests.id)
        #expect(model.composerKey(.previous))
        #expect(model.composerKey(.next))
        #expect(model.isBypassBarFocused)
        // Taken (so the editor does not send), and no mode is switched.
        #expect(model.composerKey(.submit))
        #expect(model.pendingBypassConfirmation == ModeCycleTests.id)
        #expect(model.composerDraft == "rm -rf build")
        #expect(sent.all.allSatisfy { message in
            switch message {
            case .setSessionMode, .sendText: false
            default: true
            }
        })
        // With the draft gone, Return on the still-focused bar confirms.
        model.setComposerDraft("", for: ModeCycleTests.id)
        #expect(model.composerKey(.submit))
        #expect(model.pendingBypassConfirmation == nil)
        #expect(sent.all.contains { if case .setSessionMode(_, .bypass, _) = $0 { true } else { false } })
    }

    @Test func escapeOrShiftTabOnTheFocusedBarKeepsOrMovesPastTheMode() {
        let model = makeModel(showing: ModeCycleTests.id)
        model.apply(.sessionCatalog(ModeCycleTests.catalog([.rules, .bypass])))
        #expect(model.composerKey(.previous))
        #expect(model.composerKey(.next))
        #expect(model.composerKey(.cancel))
        #expect(model.pendingBypassConfirmation == nil)
        #expect(!model.isBypassBarFocused)
        #expect(model.focus.current == .composer(sessionId: ModeCycleTests.id))
        #expect(sent.all.allSatisfy { if case .setSessionMode = $0 { false } else { true } })
        // ⇧⇥ on the focused bar moves past the question, as from the composer.
        #expect(model.composerKey(.previous))
        #expect(model.composerKey(.next))
        #expect(model.isBypassBarFocused)
        #expect(model.composerKey(.previous))
        #expect(model.pendingBypassConfirmation == nil)
        #expect(!model.isBypassBarFocused)
        // Switching sessions drops it.
        #expect(model.composerKey(.previous))
        #expect(model.composerKey(.next))
        model.switchToSession(Self.idle)
        #expect(!model.focusState.bypassFocused)
        #expect(!model.perform(.confirm))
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

    /// ↑ / ↓ reach the prompt history through the router, once the editor has found the
    /// caret on the first or last line as laid out.
    @Test func theArrowsRecallPromptsOnlyFromTheEdgeTheEditorReports() {
        let model = makeModel()
        // Before the editor checks the caret's line the key is not taken: no recall.
        #expect(!model.composerKey(.up))
        #expect(!model.handle(.up))
        #expect(model.composerDraft.isEmpty)
        model.setComposerDraft("unsent", for: Self.idle)
        #expect(model.recallByKey(.previous, in: Self.idle))
        #expect(model.composerDraft == "Now fix the worst page")
        #expect(model.recallByKey(.previous, in: Self.idle))
        #expect(model.composerDraft == "Run the crawl")
        // Nothing older: the arrow moves the caret.
        #expect(!model.recallByKey(.previous, in: Self.idle))
        #expect(model.recallByKey(.next, in: Self.idle))
        #expect(model.recallByKey(.next, in: Self.idle))
        #expect(model.composerDraft == "unsent")
        #expect(!model.recallByKey(.next, in: Self.idle))
        // The edge is only the routed key's: nothing is left set.
        #expect(!model.keyContext.caretOnFirstLine && !model.keyContext.caretOnLastLine)
        #expect(!model.composerKey(.newline))
        // Return with nothing to confirm is the editor's: it sends.
        #expect(!model.composerKey(.submit))
    }

    @Test func nothingIsRecalledWhileSomethingElseHasTheKeyboard() {
        let model = makeModel()
        // Another session's editor (a late report) recalls nothing here.
        #expect(!model.recallByKey(.previous, in: Self.working))
        #expect(model.handle(KeyInput(key: "k", modifiers: .command)))
        #expect(!model.recallByKey(.previous, in: Self.idle))
        model.closePalette()
        #expect(model.perform(.focusConversation))
        #expect(!model.recallByKey(.previous, in: Self.idle))
        #expect(model.composerDraft.isEmpty)
        model.show(.decided)
        #expect(!model.perform(.historyPrevious))
        #expect(!model.perform(.historyNext))
    }

    /// U7's rule: while the `@` picker is open the arrows are the picker's.
    @Test func noRecallWhileTheMentionPickerIsOpen() {
        let model = MentionModelTests().makeModel()
        let id = MentionModelTests.id
        model.apply(.timeline(sessionId: id, items: Self.conversation, reset: true))
        model.setComposerDraft("ask @pla", for: id)
        model.composerCaretMoved(sessionId: id, text: "ask @pla", caret: 8)
        #expect(model.mentionPicker != nil)
        #expect(!model.recallByKey(.previous, in: id))
        #expect(model.composerDraft(for: id) == "ask @pla")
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

    @Test func theRouterKnowsWhenTheCaretIsAtTheEnd() throws {
        let model = makeModel()
        let text = "one\ntwo"
        model.setComposerDraft(text, for: Self.idle)
        // Never reported: at the end.
        #expect(model.keyContext.caretAtEnd)
        model.noteComposerCaret(sessionId: Self.idle, text: text, caret: 2)
        #expect(!model.keyContext.caretAtEnd)
        model.noteComposerCaret(sessionId: Self.idle, text: text, caret: text.utf16.count)
        #expect(model.keyContext.caretAtEnd)
        // The session view hands the composer the same answer.
        let view = SessionView(model: model, session: try #require(model.selectedSession), host: nil)
        #expect(view.caretAtEnd())
        model.noteComposerCaret(sessionId: Self.idle, text: text, caret: 2)
        #expect(!view.caretAtEnd())
        model.noteComposerCaret(sessionId: Self.idle, text: text, caret: text.utf16.count)
        #expect(!model.keyContext.draftIsEmpty)
        // A selection, an offset past the text, or a report about another text is not the end.
        for caret in [nil, 99, -1] as [Int?] {
            model.noteComposerCaret(sessionId: Self.idle, text: text, caret: caret)
            #expect(!model.isComposerCaretAtEnd(in: Self.idle))
        }
        model.noteComposerCaret(sessionId: Self.idle, text: "another text", caret: 12)
        #expect(!model.keyContext.caretAtEnd)
        // Another session's caret says nothing about this one.
        model.noteComposerCaret(sessionId: Self.working, text: text, caret: 0)
        #expect(model.keyContext.caretAtEnd)
        // An emoji is two UTF-16 units: the end is after both.
        model.setComposerDraft("🙂", for: Self.idle)
        model.noteComposerCaret(sessionId: Self.idle, text: "🙂", caret: 2)
        #expect(model.isComposerCaretAtEnd(in: Self.idle))
        model.show(.decided)
        #expect(model.keyContext.caretAtEnd)
    }

    @Test func rightAtTheEndAcceptsTheHighlightedMention() {
        let model = MentionModelTests().makeModel()
        let id = MentionModelTests.id
        model.setComposerDraft("ask @pla now", for: id)
        model.composerCaretMoved(sessionId: id, text: "ask @pla now", caret: 8)
        model.noteComposerCaret(sessionId: id, text: "ask @pla now", caret: 8)
        #expect(model.mentionPicker != nil)
        // Mid-text → moves the caret.
        #expect(!model.composerKey(.right))
        #expect(model.composerDraft(for: id) == "ask @pla now")
        model.setComposerDraft("ask @pla", for: id)
        model.composerCaretMoved(sessionId: id, text: "ask @pla", caret: 8)
        model.noteComposerCaret(sessionId: id, text: "ask @pla", caret: 8)
        #expect(model.composerKey(.right))
        #expect(model.composerDraft(for: id).hasPrefix("ask @planner"))
        // With no list open → is the caret's.
        #expect(!model.composerKey(.right))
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
        // → accepts from the `/` list only with the caret at the end of the text.
        box.text = "/co"
        func withCaret(atEnd: Bool) -> Composer {
            Composer(
                text: Binding(get: { box.text }, set: { box.text = $0 }),
                isFocused: Binding(get: { box.focused }, set: { box.focused = $0 }),
                agent: .claude, permissionMode: .rules, caretAtEnd: { atEnd }, onSend: {})
        }
        #expect(!withCaret(atEnd: false).handleKey(.right))
        #expect(!composer().handleKey(.right))
        #expect(box.text == "/co")
        #expect(withCaret(atEnd: true).handleKey(.right))
        #expect(box.text.hasPrefix("/co") && box.text.count > 3)
        box.text = "plain"
        #expect(!withCaret(atEnd: true).handleKey(.right))
        #expect(!composer(disabledReason: Composer.disconnected).handleKey(.right))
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

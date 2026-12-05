import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// What VoiceOver was told, in order.
@MainActor
final class Announcements {
    private(set) var all: [Announcement] = []

    struct Announcement: Equatable {
        let text: String
        let polite: Bool
    }

    /// What the model hands the system: the text and its speech priority.
    func record(_ message: AttributedString) {
        let polite = message.accessibilitySpeechAnnouncementPriority == .low
        all.append(Announcement(text: String(message.characters), polite: polite))
    }
}

/// Spec §8a.3 and §8a.4 through `AppModel`: where the keyboard is after each thing that can
/// move it, and what the keys do there.
@MainActor
struct ApprovalFocusTests {
    /// A Codex session that works, with nothing pending.
    static let working = "s-9b10"
    /// A Claude session waiting on its approval (`Fixtures.decisions[0]`).
    static let waiting = "s-7f3a"
    /// An idle session.
    static let idle = "s-e5d2"

    let sent = SentMessages()
    let clock = TestClock()
    let spoken = Announcements()

    func makeModel(showing: String? = working, pending: [DecisionRecord] = [], onCard: Bool = true) -> AppModel {
        let (sent, clock, spoken) = (sent, clock, spoken)
        let model = AppModel(now: clock.date, clock: { clock.date })
        model.onSend = { message in
            switch message {
            case .watchTimeline, .unwatchTimeline: break
            default: sent.record(message)
            }
        }
        model.focusClock.announcer = { spoken.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: pending)))
        if let showing {
            model.show(.sessions)
            model.select(session: showing)
            // A session opens on its composer; ⌘↩ moves the keyboard to a waiting card.
            if onCard, !model.sessionDecisions(for: showing).isEmpty {
                model.jumpToApproval()
            }
        }
        return model
    }

    func approval(_ n: Int, session: String = working, age: TimeInterval = 1) -> DecisionRecord {
        Fixtures.decision(n, session: session, headline: "Run the tests", detail: "npm test", age: age)
    }

    func arrive(_ record: DecisionRecord, in model: AppModel) {
        model.apply(.event(seq: 2, .decisionCreated(record)))
    }

    func press(_ model: AppModel, _ key: Character, _ modifiers: EventModifiers = []) -> Bool {
        model.handle(KeyInput(key: key, modifiers: modifiers))
    }

    var decisions: [ClientMessage] {
        sent.all.filter { if case .decide = $0 { true } else { false } }
    }

    var interrupts: [ClientMessage] {
        sent.all.filter { if case .interrupt = $0 { true } else { false } }
    }

    // MARK: Switching (rule 3)

    @Test func openingASessionFocusesItsComposer() {
        let model = makeModel()
        #expect(model.focus.current == .composer(sessionId: Self.working))
        #expect(model.isComposerFocused)
        model.setComposerDraft("half a thought", for: Self.working)
        model.switchToSession(Self.idle)
        #expect(model.focus.current == .composer(sessionId: Self.idle))
        #expect(model.isComposerFocused)
        model.switchToSession(Self.working)
        #expect(model.composerDraft == "half a thought")
        #expect(model.focus.current == .composer(sessionId: Self.working))
    }

    @Test func leavingTheSessionFocusesTheLists() {
        let model = makeModel()
        model.show(.decided)
        #expect(model.focus.current == .sidebar)
        #expect(!model.isComposerFocused)
    }

    @Test func aSessionInATerminalFocusesTheTerminal() {
        let model = makeModel()
        model.handToTerminal()
        #expect(model.focus.current == .terminal(sessionId: Self.working))
        // An approval never takes focus from the terminal, and shows no hint there.
        arrive(approval(40), in: model)
        #expect(model.focus.current == .terminal(sessionId: Self.working))
        #expect(!model.showsApprovalHint(for: Fixtures.id(40)))
        #expect(!press(model, "y"))
        model.handToTerminal(.structured)
        #expect(model.focus.current == .composer(sessionId: Self.working))
    }

    @Test func anEndedSessionHasNoComposerToFocus() {
        let model = makeModel()
        model.apply(.event(seq: 2, .sessionRemoved(id: Self.working)))
        #expect(model.focusSessionId == Self.working)
        model.reconcileFocus()
        model.moveFocus(to: .composer(sessionId: Self.working))
        #expect(model.focus.current == .conversation(sessionId: Self.working))
        #expect(!press(model, "h"))
    }

    // MARK: Approvals arriving (rule 4)

    @Test func anApprovalNeverStealsFocusFromTyping() {
        let model = makeModel()
        model.typed("fix the te", in: Self.working)
        arrive(approval(40), in: model)
        #expect(model.focus.current == .composer(sessionId: Self.working))
        #expect(model.isComposerFocused)
        #expect(model.showsApprovalHint(for: Fixtures.id(40)))
        #expect(!model.isApprovalFocused(Fixtures.id(40)))
        // Announced politely, never assertively, while typing.
        #expect(spoken.all == [.init(text: "Codex needs approval", polite: true)])
        // `y` is text there.
        #expect(!press(model, "y"))
        #expect(decisions.isEmpty)
    }

    @Test func unsentTextKeepsFocusLongAfterTheLastKey() {
        let model = makeModel()
        model.typed("unsent", in: Self.working)
        clock.advance(60)
        arrive(approval(40), in: model)
        #expect(model.focus.current == .composer(sessionId: Self.working))
        #expect(spoken.all.map(\.polite) == [true])
    }

    @Test func aJustClearedComposerStillCountsAsTyping() {
        let model = makeModel()
        model.typed("x", in: Self.working)
        model.typed("", in: Self.working)
        clock.advance(FocusCoordinator.typingGrace - 0.1)
        arrive(approval(40), in: model)
        #expect(model.focus.current == .composer(sessionId: Self.working))
        // Typing in another session does not count here.
        let other = makeModel()
        other.noteTyped(in: Self.idle)
        arrive(approval(41), in: other)
        #expect(other.focus.current == .approval(Fixtures.id(41)))
    }

    @Test func anApprovalTakesFocusFromAnIdleEmptyComposer() {
        let model = makeModel()
        model.typed("", in: Self.working)
        clock.advance(FocusCoordinator.typingGrace)
        arrive(approval(40), in: model)
        #expect(model.focus.current == .approval(Fixtures.id(40)))
        #expect(model.isApprovalFocused(Fixtures.id(40)))
        #expect(!model.isComposerFocused)
        #expect(!model.showsApprovalHint(for: Fixtures.id(40)))
        #expect(spoken.all == [.init(text: "Codex needs approval", polite: false)])
    }

    @Test func anApprovalInAnotherSessionChangesNothingHere() {
        let model = makeModel()
        arrive(approval(40, session: Self.idle), in: model)
        #expect(model.focus.current == .composer(sessionId: Self.working))
        #expect(!model.showsApprovalHint(for: Fixtures.id(40)))
        #expect(spoken.all.isEmpty)
    }

    @Test func aSecondApprovalQueuesBehindTheFocusedOneAndIsAnnouncedPolitely() {
        let model = makeModel()
        arrive(approval(40, age: 9), in: model)
        arrive(approval(41), in: model)
        #expect(model.focus.current == .approval(Fixtures.id(40)))
        #expect(spoken.all.map(\.polite) == [false, true])
        #expect(!model.showsApprovalHint(for: Fixtures.id(41)))
    }

    /// The priority is what makes an announcement polite: low waits for speech to finish.
    @Test func aPoliteAnnouncementHasLowPriority() {
        let polite = FocusClock.message("Claude needs approval", polite: true)
        let plain = FocusClock.message("Claude needs approval", polite: false)
        #expect(polite.accessibilitySpeechAnnouncementPriority == .low)
        #expect(plain.accessibilitySpeechAnnouncementPriority == .default)
        #expect(String(polite.characters) == "Claude needs approval")
        var clock = FocusClock()
        var taken: [AttributedString] = []
        clock.announcer = { taken.append($0) }
        clock.announce("Codex needs approval", polite: true)
        #expect(taken == [FocusClock.message("Codex needs approval", polite: true)])
    }

    // MARK: Deciding by key

    @Test func jumpThenYApprovesAndFocusReturnsToTheComposer() {
        let model = makeModel()
        model.typed("still typing", in: Self.working)
        arrive(approval(40), in: model)
        #expect(press(model, KeyInput.return.key, .command))
        #expect(model.focus.current == .approval(Fixtures.id(40)))
        #expect(!model.isComposerFocused)
        #expect(press(model, "y"))
        #expect(decisions == [.decide(id: Fixtures.id(40), verdict: .allow, message: nil)])
        #expect(model.focus.current == .composer(sessionId: Self.working))
        #expect(model.isComposerFocused)
        #expect(model.composerDraft == "still typing")
    }

    /// A queue is answered key by key, but never by one key twice: after a decision moves
    /// the keyboard to the next card, the decision keys wait out the settle.
    @Test func aQueueIsAnsweredKeyByKeyAfterTheSettle() {
        let model = makeModel()
        arrive(approval(40, age: 9), in: model)
        arrive(approval(41), in: model)
        #expect(press(model, "y"))
        #expect(model.focus.current == .approval(Fixtures.id(41)))
        #expect(model.isSettling)
        for key in "yan" {
            #expect(!press(model, key))
        }
        #expect(decisions.count == 1)
        #expect(!model.isReplying)
        clock.advance(AppModel.settleDuration + 0.1)
        #expect(press(model, "y"))
        #expect(decisions.count == 2)
        #expect(model.focus.current == .composer(sessionId: Self.working))
        #expect(!model.isSettling)
    }

    /// The click or key that brings the window forward decides nothing on a focused card.
    @Test func theWindowBecomingKeySettlesAFocusedCard() {
        let model = makeModel()
        model.windowBecameKey()
        #expect(!model.isSettling)
        arrive(approval(40), in: model)
        #expect(model.focus.current == .approval(Fixtures.id(40)))
        model.windowBecameKey()
        #expect(model.isSettling)
        #expect(!press(model, "y"))
        clock.advance(AppModel.settleDuration + 0.1)
        #expect(press(model, "y"))
        #expect(decisions.count == 1)
    }

    /// Opening a session never arms the keys: its composer has focus, the card hints.
    @Test func openingASessionWithAnApprovalFocusesTheComposerAndHints() {
        let model = makeModel(showing: Self.waiting, pending: Fixtures.decisions, onCard: false)
        #expect(model.focus.current == .composer(sessionId: Self.waiting))
        #expect(model.isComposerFocused)
        #expect(model.showsApprovalHint(for: Fixtures.id(1)))
        #expect(!press(model, "y"))
        #expect(decisions.isEmpty)
        #expect(spoken.all.isEmpty)
        // From the inbox, `o` opens the card's session the same way.
        let inbox = makeModel(showing: nil, pending: Fixtures.decisions)
        #expect(press(inbox, "o"))
        #expect(inbox.focus.current == .composer(sessionId: Self.waiting))
    }

    @Test func aCardDecidedElsewhereGivesFocusBackAndTheKeysSettle() {
        let model = makeModel()
        arrive(approval(40, age: 9), in: model)
        arrive(approval(41), in: model)
        model.apply(.event(seq: 3, .decisionResolved(Fixtures.resolved(approval(40, age: 9), .denied))))
        #expect(model.focus.current == .approval(Fixtures.id(41)))
        // A `y` meant for the card that went never lands on the next one.
        #expect(model.isSettling)
        #expect(!press(model, "y"))
        #expect(decisions.isEmpty)
        clock.advance(AppModel.settleDuration + 0.1)
        #expect(press(model, "y"))
        #expect(decisions == [.decide(id: Fixtures.id(41), verdict: .allow, message: nil)])
    }

    @Test func aNeverFallsBackToAPlainAllow() {
        let model = makeModel(showing: Self.waiting, pending: [ApprovalCardFixtures.scoped(1, offers: false)])
        #expect(model.focus.current == .approval(Fixtures.id(1)))
        #expect(!press(model, "a"))
        #expect(decisions.isEmpty)
        let offered = makeModel(showing: Self.waiting, pending: [ApprovalCardFixtures.scoped(2)])
        #expect(press(offered, "a"))
        #expect(decisions == [.decide(id: Fixtures.id(2), verdict: .allow, message: nil, scope: .session)])
    }

    @Test func nOpensTheNoteAndReturnDenies() {
        let model = makeModel(showing: Self.waiting, pending: Fixtures.decisions)
        #expect(press(model, "n"))
        #expect(model.isReplying)
        #expect(decisions.isEmpty)
        model.submitReply()
        #expect(decisions == [.decide(id: Fixtures.id(1), verdict: .deny, message: nil)])
    }

    /// `y` alone never approves a plan: it puts the keyboard on Approve, and Return confirms.
    @Test func yThenReturnApprovesAPlanThatWasShown() {
        let model = makeModel(showing: Self.waiting, pending: [ApprovalCardFixtures.plan(1)])
        // Not shown in full yet: `y` only focuses the card, and Return opens nothing to send.
        #expect(press(model, "y"))
        #expect(!model.isPlanArmed(Fixtures.id(1)))
        #expect(model.cardFocusRequest == Fixtures.id(1))
        model.notePlanShown(id: Fixtures.id(1))
        #expect(press(model, "y"))
        #expect(model.isPlanArmed(Fixtures.id(1)))
        // The Approve button took the card's focus request.
        #expect(model.cardFocusRequest == nil)
        #expect(model.keyContext.confirmsCard)
        #expect(PlanApprovalCard.approveKey(armed: true) == "↩")
        #expect(PlanApprovalCard.approveKey(armed: false) == nil)
        #expect(decisions.isEmpty)
        #expect(press(model, KeyInput.return.key))
        #expect(decisions == [.decide(id: Fixtures.id(1), verdict: .allow, message: nil)])
        #expect(!model.isPlanArmed(Fixtures.id(1)))
    }

    @Test func anyOtherKeyTakesTheKeyboardOffApprove() {
        let model = makeModel(showing: Self.waiting, pending: [ApprovalCardFixtures.plan(1)])
        model.notePlanShown(id: Fixtures.id(1))
        #expect(press(model, "y"))
        #expect(press(model, "j"))
        #expect(!model.isPlanArmed(Fixtures.id(1)))
        // Return is then the list's key again: nothing is approved.
        _ = press(model, KeyInput.return.key)
        #expect(decisions.isEmpty)
        #expect(press(model, "y"))
        #expect(model.isPlanArmed(Fixtures.id(1)))
        // A key that is no shortcut goes to the composer, and disarms too.
        #expect(press(model, "x"))
        #expect(!model.isPlanArmed(Fixtures.id(1)))
        #expect(model.composerDraft == "x")
        // Leaving the card disarms.
        #expect(model.jumpToApproval())
        #expect(press(model, "y"))
        #expect(press(model, KeyInput.escape.key))
        #expect(!model.isPlanArmed(Fixtures.id(1)))
        // In the inbox `y` never arms a plan: it is not shown there.
        let inbox = makeModel(showing: nil, pending: [ApprovalCardFixtures.plan(1)])
        inbox.notePlanShown(id: Fixtures.id(1))
        #expect(press(inbox, "y"))
        #expect(!inbox.isPlanArmed(Fixtures.id(1)))
        #expect(decisions.isEmpty)
    }

    @Test func planAndFormCardsAreNeverAllowedByY() {
        let plan = makeModel(showing: Self.waiting, pending: [ApprovalCardFixtures.plan(1)])
        plan.notePlanShown(id: Fixtures.id(1))
        #expect(plan.canApprove(id: Fixtures.id(1)))
        #expect(press(plan, "y"))
        #expect(decisions.isEmpty)
        #expect(plan.selection.decisionId == Fixtures.id(1))
        // `a` is not offered on a plan: the key is nothing, and the intent only focuses.
        #expect(!press(plan, "a"))
        #expect(plan.perform(.approvalAllowForSession))
        let form = makeModel(showing: Self.waiting, pending: [ApprovalCardFixtures.form(2)])
        #expect(press(form, "y"))
        // The form's first field is asked to take the keyboard.
        #expect(form.cardFocusRequest == Fixtures.id(2))
        #expect(decisions.isEmpty)
        // `n` still opens the note on a plan.
        #expect(press(plan, "n"))
        #expect(plan.isReplying)
    }

    @Test func approvalIntentsNeverRunWhileTextIsTyped() {
        let model = makeModel(showing: Self.waiting, pending: Fixtures.decisions)
        model.moveFocus(to: .composer(sessionId: Self.waiting))
        #expect(!model.perform(.approvalAllow))
        #expect(!model.perform(.approvalDeny))
        #expect(!model.perform(.approvalAllowForSession))
        #expect(decisions.isEmpty)
        #expect(!model.isReplying)
    }

    @Test func aQuestionCardTakesFocusButNeverTheApprovalKeys() {
        let question = ApprovalCardFixtures.secretQuestion(5)
        let model = makeModel(showing: question.sessionId, pending: [question])
        #expect(model.focus.current == .approval(Fixtures.id(5)))
        #expect(model.keyContext.pendingApproval == nil)
        #expect(!press(model, "y"))
        #expect(!model.perform(.approvalAllow))
        #expect(decisions.isEmpty)
    }

    @Test func escapeOnAFocusedCardLeavesItAndNeverInterrupts() {
        let model = makeModel(showing: Self.waiting, pending: Fixtures.decisions)
        #expect(model.focus.current == .approval(Fixtures.id(1)))
        #expect(model.cancellable == .card)
        #expect(press(model, KeyInput.escape.key))
        #expect(model.focus.current == .composer(sessionId: Self.waiting))
        #expect(model.isComposerFocused)
        #expect(interrupts.isEmpty)
        #expect(model.showsApprovalHint(for: Fixtures.id(1)))
    }

    // MARK: ⌘↩

    @Test func jumpFromTheInboxOpensTheNextWaitingSessionOnItsCard() throws {
        let model = makeModel(showing: nil, pending: Fixtures.decisions)
        model.show(.decided)
        #expect(press(model, KeyInput.return.key, .command))
        #expect(model.isShowingSession)
        let shown = try #require(model.selection.sessionId)
        let front = try #require(model.sessionDecisions(for: shown).first)
        #expect(model.focus.current == .approval(front.id))
        #expect(press(model, "y"))
        #expect(decisions == [.decide(id: front.id, verdict: .allow, message: nil)])
    }

    @Test func jumpWithNothingWaitingDoesNothing() {
        let model = makeModel(showing: Self.idle)
        model.apply(.event(seq: 2, .snapshot(sessions: [Fixtures.sessions[3], Fixtures.sessions[4]], pending: [])))
        #expect(!model.jumpToApproval())
        #expect(model.selection.sessionId == Self.idle)
    }

    @Test func jumpToAFormAsksItsFirstFieldAndEndsAReplyToAnotherCard() {
        let model = makeModel(showing: Self.waiting, pending: [Fixtures.decisions[0]])
        #expect(model.perform(.reply))
        model.apply(.event(seq: 3, .decisionCreated(
            DecisionRecord(
                id: Fixtures.id(60), sessionId: Self.waiting, requestId: "r-60", toolName: "mcp__github",
                headline: "GitHub asks for details", detail: "elicitation", status: .pending, decidedBy: nil,
                reason: nil, createdAt: Fixtures.ago(5_000), decidedAt: nil, detailTruncated: false,
                form: ApprovalCardFixtures.prompt))))
        #expect(model.sessionDecisions(for: Self.waiting).first?.id == Fixtures.id(60))
        model.setEditing(.reply, false)
        #expect(model.jumpToApproval())
        #expect(!model.isReplying)
        #expect(model.focus.current == .approval(Fixtures.id(60)))
        #expect(model.cardFocusRequest == Fixtures.id(60))
    }

    // MARK: Transients (rule 2)

    @Test func closingThePaletteReturnsFocusWhereItWas() {
        let model = makeModel(showing: Self.waiting, pending: Fixtures.decisions)
        #expect(model.focus.current == .approval(Fixtures.id(1)))
        #expect(press(model, "k", .command))
        #expect(model.focus.current == .transient(.palette))
        #expect(press(model, KeyInput.escape.key))
        #expect(model.focus.current == .approval(Fixtures.id(1)))
        #expect(interrupts.isEmpty)
        // From the composer, back to the composer.
        #expect(model.perform(.focusComposer))
        #expect(press(model, "k", .command))
        #expect(!model.isComposerFocused)
        model.closePalette()
        model.reconcileFocus()
        #expect(model.focus.current == .composer(sessionId: Self.waiting))
        #expect(model.isComposerFocused)
    }

    @Test func aCardThatWentWhileThePaletteWasOpenLeavesTheComposerFocused() {
        let model = makeModel(showing: Self.waiting, pending: [Fixtures.decisions[0]])
        #expect(press(model, "k", .command))
        model.apply(.event(seq: 3, .decisionResolved(Fixtures.resolved(Fixtures.decisions[0], .allowed))))
        #expect(model.focus.current == .transient(.palette))
        #expect(press(model, KeyInput.escape.key))
        #expect(model.focus.current == .composer(sessionId: Self.waiting))
        #expect(model.isComposerFocused)
    }

    @Test func escapeNeverInterruptsWhileSomethingIsOpen() {
        let model = makeModel()
        #expect(press(model, "k", .command))
        #expect(press(model, KeyInput.escape.key))
        #expect(model.palette == nil)
        #expect(interrupts.isEmpty)
        model.open(.context, sessionId: Self.working)
        model.reconcileFocus()
        #expect(model.focus.current == .transient(.panel(.context)))
        #expect(!press(model, "j"))
        model.closePanel()
        model.reconcileFocus()
        #expect(model.focus.current == .composer(sessionId: Self.working))
    }

    @Test func theNewSessionSheetGivesFocusBack() {
        let model = makeModel()
        #expect(press(model, "n", .command))
        model.reconcileFocus()
        #expect(model.focus.current == .transient(.sheet(FocusSheet.newSession)))
        model.cancelNewSession()
        model.reconcileFocus()
        #expect(model.focus.current == .composer(sessionId: Self.working))
        #expect(model.isComposerFocused)
    }

    @Test func aSidebarClickClosesWhatIsOpen() {
        let model = makeModel()
        #expect(press(model, "k", .command))
        model.sidebarClicked()
        #expect(model.palette == nil)
        #expect(model.toggleShortcuts())
        model.sidebarClicked()
        #expect(!model.isShowingShortcuts)
        #expect(model.focus.current == .composer(sessionId: Self.working))
    }

    // MARK: Shortcut overlay

    /// The palette's keys: the overlay lists them wherever it opens (the palette opens anywhere).
    static let paletteKeys = ShortcutCatalog.assistant(thread: false, board: false, palette: true)

    @Test func theOverlayOpensAnywhereAndGivesTheComposerBack() {
        let model = makeModel()
        #expect(press(model, "/", .command))
        #expect(model.isShowingShortcuts)
        #expect(model.focus.current == .transient(.shortcuts))
        #expect(!model.isComposerFocused)
        // It lists what works where focus was: the composer, and the palette's ⌥↩.
        #expect(model.activeShortcuts == ShortcutCatalog.active(
            for: .composer(sessionId: Self.working), session: Fixtures.sessions[3]) + Self.paletteKeys)
        #expect(model.cancellable == .shortcuts)
        #expect(press(model, KeyInput.escape.key))
        #expect(!model.isShowingShortcuts)
        #expect(model.focus.current == .composer(sessionId: Self.working))
        #expect(model.isComposerFocused)
        #expect(interrupts.isEmpty)
        // ⌘/ again closes it too.
        #expect(press(model, "/", .command))
        #expect(press(model, "/", .command))
        #expect(!model.isShowingShortcuts)
        model.closeShortcuts()
    }

    @Test func questionMarkOpensItOnAListAndIsTextInTheComposer() {
        let model = makeModel()
        #expect(!press(model, "?", .shift))
        #expect(!model.isShowingShortcuts)
        model.show(.decided)
        #expect(press(model, "?", .shift))
        #expect(model.isShowingShortcuts)
        #expect(model.activeShortcuts == ShortcutCatalog.active(for: .sidebar, session: nil) + Self.paletteKeys)
        // ⌘/ is a window shortcut: it works while a field has the keyboard, `?` does not.
        model.closeShortcuts()
        model.setEditing(.search, true)
        #expect(!press(model, "?", .shift))
        #expect(press(model, "/", .command))
        #expect(model.isShowingShortcuts)
    }

    // MARK: Typing on the list (rule 5)

    @Test func aPrintableKeyOnTheConversationGoesToTheComposer() {
        let model = makeModel()
        model.setComposerDraft("so", for: Self.working)
        #expect(model.perform(.focusConversation))
        #expect(model.focus.current == .conversation(sessionId: Self.working))
        #expect(!model.isComposerFocused)
        let carets = model.composerCaretRequest
        #expect(press(model, "h"))
        #expect(model.composerDraft == "soh")
        #expect(model.focus.current == .composer(sessionId: Self.working))
        #expect(model.isComposerFocused)
        #expect(model.composerCaretRequest == carets + 1)
        // It counts as typing: an approval now only hints.
        arrive(approval(40), in: model)
        #expect(model.focus.current == .composer(sessionId: Self.working))
        #expect(sent.all.allSatisfy { if case .sendText = $0 { false } else { true } })
    }

    @Test func aCapitalAndAnEmojiAreKept() {
        let model = makeModel()
        #expect(model.perform(.focusConversation))
        #expect(press(model, "h", .shift))
        #expect(model.perform(.focusConversation))
        #expect(press(model, "🙂"))
        #expect(model.composerDraft == "H🙂")
    }

    @Test func listKeysAndChordsOnTheConversationAreNotTyped() {
        let model = makeModel()
        #expect(model.perform(.focusConversation))
        #expect(press(model, "j"))
        #expect(!press(model, KeyInput.tab.key))
        #expect(!press(model, "h", .control))
        #expect(model.composerDraft.isEmpty)
        #expect(model.focus.current == .conversation(sessionId: Self.working))
        // Offline for good there is no composer to type into.
        model.apply(.failed("ssh: connect timed out"))
        #expect(!press(model, "h"))
        #expect(model.composerDraft.isEmpty)
    }

    /// ⌘L always focuses the composer; ⌘⇧L the conversation.
    @Test func commandLFocusesTheComposerAndShiftCommandLTheConversation() {
        let model = makeModel()
        #expect(press(model, "l", .command))
        #expect(model.focus.current == .composer(sessionId: Self.working))
        #expect(press(model, "L", [.command, .shift]))
        #expect(model.focus.current == .conversation(sessionId: Self.working))
        #expect(!model.isComposerFocused)
        #expect(press(model, "l", [.command, .shift]))
        #expect(model.focus.current == .conversation(sessionId: Self.working))
        #expect(press(model, "l", .command))
        #expect(model.focus.current == .composer(sessionId: Self.working))
        #expect(model.isComposerFocused)
        // From a card too.
        arrive(approval(40), in: model)
        #expect(model.jumpToApproval())
        #expect(press(model, "l", .command))
        #expect(model.focus.current == .composer(sessionId: Self.working))
        model.handToTerminal()
        #expect(!press(model, "l", .command))
        #expect(!press(model, "l", [.command, .shift]))
        model.show(.decided)
        #expect(!press(model, "l", .command))
        #expect(!press(model, "l", [.command, .shift]))
    }

    /// A key typed on a focused card that is no shortcut goes to the composer.
    @Test func aLetterTypedOnAFocusedCardGoesToTheComposer() {
        let model = makeModel(showing: Self.waiting, pending: Fixtures.decisions)
        #expect(model.focus.current == .approval(Fixtures.id(1)))
        #expect(press(model, "h"))
        #expect(model.composerDraft == "h")
        #expect(model.focus.current == .composer(sessionId: Self.waiting))
        #expect(decisions.isEmpty)
        // In the inbox there is no composer: the key is nothing.
        let inbox = makeModel(showing: nil, pending: Fixtures.decisions)
        #expect(!press(inbox, "h"))
    }

    // MARK: Fields give focus back

    @Test func focusReturnsToTheComposerAfterSearch() {
        let model = makeModel()
        #expect(press(model, "f", .command))
        model.setEditing(.search, true)
        #expect(model.focus.current == .transient(.sheet(FocusSheet.field)))
        #expect(!model.isComposerFocused)
        model.query = "gallery"
        #expect(press(model, KeyInput.escape.key))
        #expect(model.query.isEmpty)
        #expect(model.focus.current == .composer(sessionId: Self.working))
        #expect(model.isComposerFocused)
        // Left by a click elsewhere: the same.
        model.setEditing(.search, true)
        model.setEditing(.search, false)
        #expect(model.focus.current == .composer(sessionId: Self.working))
        #expect(model.isComposerFocused)
    }

    @Test func focusReturnsToTheComposerAfterARename() {
        let model = makeModel()
        #expect(press(model, "R", [.command, .shift]))
        model.setEditing(.sessionName, true)
        #expect(model.focus.current == .transient(.sheet(FocusSheet.field)))
        #expect(press(model, KeyInput.escape.key))
        #expect(model.renamingSessionId == nil)
        #expect(model.focus.current == .composer(sessionId: Self.working))
        #expect(model.isComposerFocused)
    }

    @Test func focusReturnsToTheListAfterSearchOnAProjectPage() {
        let model = makeModel(showing: nil, pending: Fixtures.decisions)
        model.openProject(Fixtures.sessions[0].projectPath)
        #expect(model.focus.current == .sidebar)
        model.setEditing(.search, true)
        #expect(model.focus.current == .transient(.sheet(FocusSheet.field)))
        #expect(press(model, KeyInput.escape.key))
        #expect(model.focus.current == .sidebar)
        #expect(model.isShowingProject)
        #expect(model.rootTakesKeyboard)
    }

    @Test func focusReturnsToTheCardAfterItsNoteIsCancelled() {
        let model = makeModel(showing: Self.waiting, pending: Fixtures.decisions)
        #expect(press(model, "n"))
        model.setEditing(.reply, true)
        #expect(model.focus.current == .transient(.sheet(FocusSheet.field)))
        #expect(press(model, KeyInput.escape.key))
        #expect(!model.isReplying)
        #expect(model.focus.current == .approval(Fixtures.id(1)))
        // Sent: the card is gone, and the composer it took focus from has the keyboard.
        #expect(press(model, "n"))
        model.setEditing(.reply, true)
        model.submitReply()
        model.setEditing(.reply, false)
        #expect(decisions.count == 1)
        #expect(model.focus.current == .composer(sessionId: Self.waiting))
    }

    @Test func jumpWhileAFieldHasTheKeyboardLeavesTheField() {
        let model = makeModel(showing: Self.waiting, pending: Fixtures.decisions, onCard: false)
        model.setEditing(.search, true)
        #expect(press(model, KeyInput.return.key, .command))
        #expect(!model.isEditingText)
        #expect(model.focus.current == .approval(Fixtures.id(1)))
    }

    @Test func theCoordinatorFollowsAClickIntoAndOutOfTheComposer() {
        let model = makeModel()
        model.isComposerFocused = false
        #expect(model.focus.current == .conversation(sessionId: Self.working))
        model.isComposerFocused = true
        #expect(model.focus.current == .composer(sessionId: Self.working))
    }

    // MARK: The inbox

    @Test func inTheInboxTheSelectedCardIsTheFocusedOne() {
        let model = makeModel(showing: nil, pending: Fixtures.decisions)
        #expect(model.focus.current == .approval(Fixtures.id(1)))
        model.select(decision: Fixtures.id(3))
        #expect(model.focus.current == .approval(Fixtures.id(3)))
        model.apply(.event(seq: 2, .snapshot(sessions: Fixtures.sessions, pending: [])))
        #expect(model.focus.current == .sidebar)
        #expect(!press(model, "y"))
        // No hint in a list: the hint is the session view's.
        #expect(!model.showsApprovalHint(for: Fixtures.id(1)))
    }
}

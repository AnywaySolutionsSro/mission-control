import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Focus and the keys at their edges (spec §8a.3, §8a.4): a card replaced in one update, the
/// terminal behind a closed overlay, a plan approved from the list, and the rewind keys with
/// nowhere to move.
@MainActor
struct FocusEdgeTests {
    let approvals = ApprovalFocusTests()
    let keys = ComposerKeyTests()

    // MARK: Approvals

    /// The focused card went and a new one came in the same update: nothing waited behind
    /// the first, so the new one arrives the usual way and takes focus from the idle composer.
    /// A `y` meant for the card that went still never lands on it: the keys settle first.
    @Test func aCardReplacedInOneUpdateArrivesAsANewCard() {
        let model = approvals.makeModel()
        approvals.arrive(approvals.approval(40), in: model)
        #expect(model.focus.current == .approval(Fixtures.id(40)))
        model.apply(.event(seq: 3, .snapshot(sessions: Fixtures.sessions, pending: [approvals.approval(41)])))
        #expect(model.focus.current == .approval(Fixtures.id(41)))
        #expect(model.isSettling)
        #expect(!approvals.press(model, "y"))
        #expect(approvals.decisions.isEmpty)
        approvals.clock.advance(AppModel.settleDuration + 0.1)
        #expect(approvals.press(model, "y"))
        #expect(approvals.decisions == [.decide(id: Fixtures.id(41), verdict: .allow, message: nil)])
    }

    /// Approve on a plan in the inbox never approves it: its card is selected and asked to
    /// take the keyboard, where the user picks how to go on.
    @Test func approvingAPlanFromTheListOnlyFocusesItsCard() {
        let model = approvals.makeModel(showing: nil, pending: [ApprovalCardFixtures.plan(1)])
        model.show(.inbox)
        model.approveSelected()
        #expect(approvals.decisions.isEmpty)
        #expect(model.selection.decisionId == Fixtures.id(1))
        #expect(model.cardFocusRequest == Fixtures.id(1))
    }

    // MARK: The terminal

    /// ⌘/ over a session in a terminal gives the keyboard back to the terminal when it
    /// closes, even after a late report from the composer that went with the conversation.
    @Test func theOverlayGivesTheKeyboardBackToTheTerminal() {
        let model = approvals.makeModel()
        model.handToTerminal()
        #expect(model.focus.current == .terminal(sessionId: ApprovalFocusTests.working))
        #expect(model.perform(.showShortcuts, isCommandChord: true))
        #expect(model.focus.current == .transient(.shortcuts))
        model.isComposerFocused = true
        model.closeShortcuts()
        #expect(model.focus.current == .terminal(sessionId: ApprovalFocusTests.working))
        #expect(!model.isComposerFocused)
    }

    // MARK: Escape's helpers

    /// With nothing of theirs open, the `@` picker's and the answer card's Escape do nothing.
    @Test func escapeHelpersWithNothingOpenDoNothing() {
        let model = keys.makeModel()
        #expect(!model.dismissMentionPicker())
        #expect(!model.dismissShownOutput())
        model.apply(.commandOutput(sessionId: ComposerKeyTests.idle, command: .review, output: .done))
        model.show(.decided)
        #expect(!model.dismissShownOutput())
        #expect(model.commandOutputs[ComposerKeyTests.idle] != nil)
    }

    // MARK: Rewind by keys

    /// Esc Esc's question moved to a row that is not a user message (the rewind API takes
    /// any row): the arrows are still the question's, and move it nowhere.
    @Test func arrowsOnAQuestionAboutAnotherRowMoveNothing() {
        let model = keys.makeModel()
        _ = model.composerKey(.cancel)
        keys.clock.advance(0.1)
        _ = model.composerKey(.cancel)
        #expect(model.rewind?.itemId == "u-2")
        model.rewindConversation(to: "a-1", sessionId: ComposerKeyTests.idle)
        model.reconcileFocus()
        #expect(model.composerKey(.up))
        #expect(model.composerKey(.down))
        #expect(model.rewind?.itemId == "a-1")
    }
}

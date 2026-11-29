import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// U6 fix round 1: the shortcut overlay's keys, inbox key caps,
/// the window becoming key, and the start picker's rows.
@MainActor
struct FocusFixTests {
    static let waiting = ApprovalFocusTests.waiting

    func makeModel(pending: [DecisionRecord] = Fixtures.decisions, showing: String? = waiting) -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.focusClock.announcer = { _ in }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: pending)))
        if let showing {
            model.show(.sessions)
            model.select(session: showing)
        }
        return model
    }

    // MARK: Shortcut overlay

    @Test func arrowsAndPageKeysScrollTheOverlay() {
        let model = makeModel()
        #expect(!model.scrollShortcuts(by: 1))
        #expect(model.toggleShortcuts())
        #expect(model.focusState.shortcutsScroll == 0)
        #expect(model.handle(.down))
        #expect(model.handle(.down))
        #expect(model.focusState.shortcutsScroll == 2)
        #expect(model.handle(.up))
        #expect(model.focusState.shortcutsScroll == 1)
        #expect(model.handle(.pageDown))
        #expect(model.focusState.shortcutsScroll == 1 + AppModel.shortcutsPage)
        // It stops at both ends.
        for _ in 0..<20 { _ = model.handle(.pageDown) }
        let end = model.focusState.shortcutsScroll
        #expect(end > 0 && end < 60)
        #expect(model.handle(.pageDown))
        #expect(model.focusState.shortcutsScroll == end)
        for _ in 0..<20 { _ = model.handle(.pageUp) }
        #expect(model.focusState.shortcutsScroll == 0)
        // Opened again it starts at the top; other keys do nothing while it is open.
        _ = model.handle(.down)
        #expect(!model.handle(.character("j")))
        #expect(!model.handle(.return))
        model.closeShortcuts()
        #expect(model.toggleShortcuts())
        #expect(model.focusState.shortcutsScroll == 0)
    }

    // MARK: Inbox

    @Test func onlyTheSelectedInboxCardDrawsItsKeys() {
        let model = makeModel(showing: nil)
        let cards = model.cards
        let selected = DecisionCard(model: model, card: cards[0], isSelected: true, isReplying: false, canDecide: true)
        let other = DecisionCard(model: model, card: cards[1], isSelected: false, isReplying: false, canDecide: true)
        #expect(selected.key(.approvalAllow) == "Y")
        #expect(selected.key(.approvalDeny) == "N")
        #expect(selected.key(.reply) == "R")
        #expect(other.key(.approvalAllow) == nil)
        #expect(other.key(.reply) == nil)
    }

    // MARK: Window

    @Test func theRootViewTellsTheModelWhenAWindowBecomesKey() {
        let clock = TestClock()
        let model = AppModel(now: clock.date, clock: { clock.date })
        model.focusClock.announcer = { _ in }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: Fixtures.decisions)))
        let root = RootView(model: model, terminalHost: nil)
        #expect(model.focus.current == .approval(Fixtures.id(1)))
        root.windowBecameKey(Notification(name: NSWindow.didBecomeKeyNotification))
        #expect(model.isSettling)
        #expect(!model.handle(.character("y")))
        clock.advance(AppModel.settleDuration + 0.1)
        #expect(model.handle(.character("y")))
    }

    // MARK: Start picker

    @Test func theStartPickerSplitsItsModesOverTwoRows() {
        let rows = StartSessionPicker.rows
        #expect(rows.first + rows.second == PermissionModeStyle.startModes)
        #expect(rows.first.count == 2 && rows.second.count == 2)
    }

    // MARK: Bars and labels

    @Test func theSessionViewLabelsItsSignInAndAnswerRegions() {
        #expect(SessionView.signInLabel == "Sign-in pages")
        #expect(SessionView.commandOutputLabel == "Command answer")
        #expect(BypassConfirmBar.reachKey == "⇥")
    }
}

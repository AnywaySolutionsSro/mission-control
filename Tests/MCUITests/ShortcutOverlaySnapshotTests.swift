import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// U6: the shortcut overlay, the "⌘↩ to review" hint, and a focused card's key hints, dark
/// and light.
@MainActor
struct ShortcutOverlaySnapshotTests {
    static let session = SessionApprovalFixtures.session

    func model(_ pending: [DecisionRecord]) -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.focusClock.announcer = { _ in }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: pending)))
        model.show(.sessions)
        model.select(session: Self.session)
        // A session opens on its composer; ⌘↩ moves the keyboard to its card.
        if !pending.isEmpty {
            model.jumpToApproval()
        }
        return model
    }

    func stack(_ model: AppModel) -> some View {
        Canvas(alignment: .topLeading) {
            InlineApprovals(model: model, sessionId: Self.session)
        }
    }

    /// The overlay as opened from a focused approval card: every scope that works there.
    @Test func shortcutOverlay() {
        let model = model([ApprovalCardFixtures.scoped(1)])
        #expect(model.focus.current == .approval(Fixtures.id(1)))
        #expect(model.toggleShortcuts())
        let groups = ShortcutGroup.groups(of: model.activeShortcuts)
        #expect(groups.map(\.title) == ["Anywhere", "Approval card", "Session", "Lists", "Command palette"])
        assertAppearances(
            of: ShortcutOverlayHost(model: model).background(Palette.canvas), size: CGSize(width: 860, height: 640),
            named: "shortcut-overlay")
    }

    /// From the composer the overlay also says what typing does.
    @Test func shortcutOverlayFromTheComposer() {
        let model = model([])
        #expect(model.toggleShortcuts())
        assertAppearances(
            of: ShortcutOverlayHost(model: model).background(Palette.canvas), size: CGSize(width: 860, height: 640),
            named: "shortcut-overlay-composer")
    }

    /// Closed, the host draws nothing.
    @Test func theOverlayHostIsEmptyWhileClosed() {
        let model = model([])
        assertAppearances(
            of: ShortcutOverlayHost(model: model).background(Palette.canvas), size: CGSize(width: 320, height: 120),
            named: "shortcut-overlay-closed")
    }

    /// The card arrived while the user typed: focus stays, and the card says how to reach it.
    @Test func approvalHint() {
        let model = model([])
        model.typed("still typing", in: Self.session)
        model.apply(.event(seq: 2, .decisionCreated(SessionApprovalFixtures.pending[3])))
        #expect(model.showsApprovalHint(for: SessionApprovalFixtures.pending[3].id))
        #expect(ApprovalHint.key == "⌘↩")
        #expect(ApprovalHint.accessibilityLabel.contains("Command Return"))
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 300), named: "approval-hint")
    }

    /// A focused card: the ring, and each button's key from the catalog (`y`, `n`, `a`, `r`).
    @Test func approvalCardKeyHints() {
        let model = model([ApprovalCardFixtures.scoped(1)])
        #expect(model.isApprovalFocused(Fixtures.id(1)))
        let card = InlineApprovalCard(
            model: model, card: model.sessionDecisions(for: Self.session)[0], position: nil, isReplying: false,
            showsKeys: true)
        #expect(card.key(.approvalAllow) == "Y")
        #expect(card.key(.approvalDeny) == "N")
        #expect(ScopeControl.key(.approvalAllowForSession, shown: true) == "A")
        #expect(ScopeControl.key(.approvalAllowForSession, shown: false) == nil)
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 300), named: "approval-card-key-hints")
    }

    /// Without the keyboard a card draws no key: its keys would do nothing.
    @Test func anUnfocusedCardDrawsNoKeys() {
        let model = model([])
        model.apply(.event(seq: 2, .snapshot(sessions: Fixtures.sessions, pending: [SessionApprovalFixtures.pending[3]])))
        let card = InlineApprovalCard(
            model: model, card: model.sessionDecisions(for: Self.session)[0], position: nil, isReplying: false)
        #expect(card.key(.approvalAllow) == nil)
        #expect(card.key(.reply) == nil)
    }

    /// `y` put the keyboard on a plan's Approve button: the ring, and Return's key.
    @Test func planCardArmedByY() {
        let model = model([ApprovalCardFixtures.plan(1)])
        model.notePlanShown(id: Fixtures.id(1))
        #expect(model.handle(.character("y")))
        #expect(model.isPlanArmed(Fixtures.id(1)))
        assertAppearances(of: stack(model), size: CGSize(width: 760, height: 380), named: "plan-card-armed")
    }

    /// "Allow everything?" before and after Tab moved the keyboard to it.
    @Test func bypassBarFocus() {
        let bars = Canvas {
            VStack(spacing: 16) {
                BypassConfirmBar(confirmation: BypassConfirmation(confirm: {}, cancel: {}))
                BypassConfirmBar(confirmation: BypassConfirmation(confirm: {}, cancel: {}, isFocused: true))
            }
        }
        assertAppearances(of: bars, size: CGSize(width: 760, height: 220), named: "bypass-bar-focus")
    }

    /// The overlay scrolled by the keys.
    @Test func shortcutOverlayScrolled() {
        let model = model([ApprovalCardFixtures.scoped(1)])
        #expect(model.toggleShortcuts())
        #expect(model.handle(.pageDown))
        assertAppearances(
            of: ShortcutOverlayHost(model: model).background(Palette.canvas), size: CGSize(width: 860, height: 640),
            named: "shortcut-overlay-scrolled")
    }

    /// The start picker in a column too narrow for its four pills (the supervisor column of
    /// a 1280 pt window), and in one with room.
    @Test func startPickerNarrowAndWide() {
        let model = Models.projectPage(state: ProjectFixtures.state(thread: ProjectFixtures.threadWithProposal))
        let idea = StartTarget.idea(Fixtures.id(101))
        let picker = StartSessionPicker(model: model, target: idea, approvedPrompt: "")
        let both = Canvas(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 24) {
                picker.frame(width: 320)
                picker.frame(width: 640)
            }
        }
        assertAppearances(of: both, size: CGSize(width: 720, height: 300), named: "start-picker-widths")
    }

    @Test func theFocusRingDrawsOnlyWhileFocused() {
        let shape = RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous)
        let tile = Color.clear.frame(width: 200, height: 80)
        assertAppearances(
            of: Canvas { VStack(spacing: 16) { tile.focusRing(true, shape: shape); tile.focusRing(false, shape: shape) } },
            size: CGSize(width: 280, height: 260), named: "focus-ring")
    }
}

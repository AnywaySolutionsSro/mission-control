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
        model.focusClock.announce = { _, _ in }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: pending)))
        model.show(.sessions)
        model.select(session: Self.session)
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
        #expect(groups.map(\.title) == ["Anywhere", "Session", "Lists", "Approval card"])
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
        let model = model([SessionApprovalFixtures.pending[3]])
        let card = InlineApprovalCard(
            model: model, card: model.sessionDecisions(for: Self.session)[0], position: nil, isReplying: false)
        #expect(card.key(.approvalAllow) == nil)
        #expect(card.key(.reply) == nil)
    }

    @Test func theFocusRingDrawsOnlyWhileFocused() {
        let shape = RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous)
        let tile = Color.clear.frame(width: 200, height: 80)
        assertAppearances(
            of: Canvas { VStack(spacing: 16) { tile.focusRing(true, shape: shape); tile.focusRing(false, shape: shape) } },
            size: CGSize(width: 280, height: 260), named: "focus-ring")
    }
}

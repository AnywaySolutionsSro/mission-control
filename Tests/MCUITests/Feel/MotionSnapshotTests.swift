import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The "Jump to latest" pill, and the palette and a card under Reduce Motion: what they
/// show once settled is the same; only how they arrive differs.
@MainActor
struct MotionSnapshotTests {
    @Test func jumpToLatest() {
        let pills = Canvas {
            VStack(spacing: Metrics.md) {
                JumpToLatestPill(unseenCount: 0, onJump: {})
                JumpToLatestPill(unseenCount: 12, onJump: {})
            }
        }
        assertAppearances(of: pills, size: CGSize(width: 320, height: 160), named: "jump-to-latest")
    }

    @Test func thePillJumpsWithEndOrCommandDown() {
        var jumps = 0
        let pill = JumpToLatestPill(unseenCount: 2, onJump: { jumps += 1 })
        pill.onJump()
        #expect(jumps == 1)
        #expect(JumpToLatestPill.keys == [
            KeyboardShortcut(.end, modifiers: []), KeyboardShortcut(.downArrow, modifiers: .command),
        ])
    }

    @Test func paletteUnderReduceMotion() {
        let index = CommandPalette.index(catalog: CommandPaletteTests.claude, agent: .claude)
        let state = PaletteState(sessionId: CommandPaletteTests.id, index: index, returnTo: .none).querying("co")
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let view = Canvas(alignment: .top) { CommandPaletteView(state: state, actions: PaletteActions(model: model)) }
            .environment(\._accessibilityReduceMotion, true)
        assertAppearances(of: view, size: CGSize(width: 720, height: 520), named: "palette-reduced-motion")
    }

    @Test func cardUnderReduceMotion() {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [SessionApprovalFixtures.pending[3]])))
        model.show(.sessions)
        model.select(session: SessionApprovalFixtures.session)
        let view = Canvas(alignment: .topLeading) {
            InlineApprovals(model: model, sessionId: SessionApprovalFixtures.session)
        }
        .environment(\._accessibilityReduceMotion, true)
        assertAppearances(of: view, size: CGSize(width: 760, height: 300), named: "card-reduced-motion")
    }
}

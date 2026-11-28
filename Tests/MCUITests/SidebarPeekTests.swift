import Foundation
import Testing
@testable import MCUI

@MainActor
struct SidebarPeekTests {
    static let atelier = "/Users/me/code/atelier"
    static let billing = "/Users/me/code/billing-api"

    /// Moving from the sidebar onto a project's popover keeps the sidebar open; leaving both
    /// lets it collapse.
    @Test func thePopoverCountsAsTheSidebar() async {
        let layout = SidebarLayout(sleep: RecordingSleep().sleep)
        layout.setPointerInside(true)
        await layout.pendingHover?.value
        #expect(layout.isHoverExpanded)
        layout.setPeekHovered(true)
        layout.setPointerInside(false)
        #expect(layout.isPointerInside)
        #expect(layout.pendingHover == nil)
        #expect(layout.isExpanded)
        layout.setPeekHovered(false)
        #expect(!layout.isPointerInside)
        await layout.pendingHover?.value
        #expect(!layout.isExpanded)
    }

    @Test func opensAfterTheDelayAndClosesWhenThePointerLeaves() async {
        let clock = RecordingSleep()
        let peek = SidebarPeek(sleep: clock.sleep)
        #expect(peek.delays == .standard)
        peek.hoverRow(Self.atelier, inside: true)
        #expect(peek.projectPath == nil)
        await peek.pending?.value
        #expect(peek.projectPath == Self.atelier)
        #expect(peek.pending == nil)
        peek.hoverRow(Self.atelier, inside: false)
        await peek.pending?.value
        #expect(peek.projectPath == nil)
        #expect(clock.durations == [SidebarPeek.Delays.standard.open, SidebarPeek.Delays.standard.close])
    }

    @Test func aRealDelaySettles() async {
        let peek = SidebarPeek(delays: .init(open: .zero, close: .zero))
        peek.hoverRow(Self.atelier, inside: true)
        await peek.pending?.value
        #expect(peek.projectPath == Self.atelier)
    }

    @Test func staysOpenWhileThePointerIsOnThePopover() async {
        let peek = SidebarPeek(sleep: RecordingSleep().sleep)
        peek.hoverRow(Self.atelier, inside: true)
        await peek.pending?.value
        peek.hoverRow(Self.atelier, inside: false)
        peek.hoverPopover(true)
        #expect(peek.pending == nil)
        #expect(peek.projectPath == Self.atelier)
        peek.hoverPopover(false)
        await peek.pending?.value
        #expect(peek.projectPath == nil)
    }

    @Test func movesToAnotherProjectsRow() async {
        let peek = SidebarPeek(sleep: RecordingSleep().sleep)
        peek.hoverRow(Self.atelier, inside: true)
        await peek.pending?.value
        peek.hoverRow(Self.billing, inside: true)
        // The old row's late exit does not close the new one.
        peek.hoverRow(Self.atelier, inside: false)
        await peek.pending?.value
        #expect(peek.projectPath == Self.billing)
    }

    @Test func aSweepingPointerOpensNothing() async {
        let peek = SidebarPeek(delays: .init(open: .seconds(30), close: .seconds(30)))
        peek.hoverRow(Self.atelier, inside: true)
        let opening = peek.pending
        peek.hoverRow(Self.atelier, inside: false)
        #expect(peek.pending == nil)
        await opening?.value
        #expect(peek.projectPath == nil)
    }

    @Test func dismissClosesAtOnce() async {
        let peek = SidebarPeek(sleep: RecordingSleep().sleep)
        peek.hoverRow(Self.atelier, inside: true)
        await peek.pending?.value
        peek.hoverPopover(true)
        peek.dismiss()
        #expect(peek.projectPath == nil)
        #expect(peek.pending == nil)
        peek.hoverRow(Self.billing, inside: true)
        let opening = peek.pending
        peek.dismiss()
        await opening?.value
        #expect(peek.projectPath == nil)
    }
}

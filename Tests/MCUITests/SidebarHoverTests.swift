import AppKit
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct SidebarHoverTests {
    // MARK: Look

    @Test func anUnselectedRowTintsOnlyWhileHovered() {
        #expect(SidebarHoverLook.fill(isSelected: false, isHovered: false) == .clear)
        #expect(SidebarHoverLook.fill(isSelected: false, isHovered: true) == Palette.neutralSoft)
        #expect(SidebarHoverLook.lift(isSelected: false, isHovered: true) == .clear)
    }

    @Test func theSelectedRowKeepsItsAccentAndLiftsOnHover() {
        #expect(SidebarHoverLook.fill(isSelected: true, isHovered: false) == Palette.accentSoft)
        #expect(SidebarHoverLook.fill(isSelected: true, isHovered: true) == Palette.accentSoft)
        #expect(SidebarHoverLook.lift(isSelected: true, isHovered: false) == .clear)
        #expect(SidebarHoverLook.lift(isSelected: true, isHovered: true) == Palette.neutralSoft)
    }

    @Test func theHighlightSpansTheRowOrTheRailTile() {
        #expect(SidebarHoverLook.width(isExpanded: true) == nil)
        #expect(SidebarHoverLook.width(isExpanded: false) == Metrics.sidebarRailItem)
    }

    @Test func inkBrightensWhileHovered() {
        var environment = EnvironmentValues()
        let ink = SidebarInk(rest: Palette.textSecondary)
        #expect(ink.resolve(in: environment) == Palette.textSecondary)
        environment.sidebarHovered = true
        #expect(ink.resolve(in: environment) == Palette.textPrimary)
    }

    @Test func theFadeIsQuickAndStillUnderReduceMotion() {
        #expect(Motion.hover(reduceMotion: false) == Motion.hoverFade)
        #expect(Motion.hover(reduceMotion: true) == nil)
    }

    @Test func thePointerIsTracked() {
        let pointer = SidebarPointer()
        #expect(!pointer.isInside)
        pointer.set(true)
        #expect(pointer.isInside)
        pointer.set(false)
        #expect(!pointer.isInside)
    }

    // MARK: Snapshots

    /// An area, a project, the selected session, the pin and the connection, hovered.
    func hovered(_ model: AppModel) -> Set<SidebarHoverTarget> {
        [.area(.inbox), .project(model.sidebarProjects[2].id), .session("s-21c9"), .pin, .connection]
    }

    @Test func hoveredRail() {
        let model = Models.typical()
        model.openLiveView(sessionId: "s-21c9")
        assertAppearances(
            of: Sidebar(model: model, hostLabel: "studio.local", layout: SidebarLayout())
                .environment(\.sidebarHoverPreview, hovered(model))
                .padding(Metrics.windowInset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.canvas),
            size: CGSize(width: 96, height: 760),
            named: "sidebar-rail-hover"
        )
    }

    @Test func hoveredExpanded() {
        let model = Models.typical()
        model.openLiveView(sessionId: "s-21c9")
        assertAppearances(
            of: Sidebar(model: model, hostLabel: "studio.local", layout: SidebarLayout(isPinned: true))
                .environment(\.sidebarHoverPreview, hovered(model))
                .padding(Metrics.windowInset)
                .background(Palette.canvas),
            size: CGSize(width: 260, height: 760),
            named: "sidebar-expanded-hover"
        )
    }
}

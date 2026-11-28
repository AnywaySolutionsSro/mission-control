import Foundation
import SwiftUI
import Testing
@testable import MCUI

/// Records each delay it is asked to wait, and returns at once.
final class RecordingSleep: @unchecked Sendable {
    private let lock = NSLock()
    private var slept: [Duration] = []

    var durations: [Duration] {
        lock.withLock { slept }
    }

    var sleep: SidebarLayout.Sleep {
        { [self] duration in lock.withLock { slept.append(duration) } }
    }
}

@MainActor
struct SidebarLayoutTests {
    static let delays = SidebarLayout.Delays(enter: .milliseconds(120), exit: .milliseconds(300))

    @Test func startsAsACollapsedUnpinnedRail() {
        let layout = SidebarLayout()
        #expect(!layout.isPinned)
        #expect(!layout.isExpanded)
        #expect(!layout.isOverlaying)
        #expect(layout.width == Metrics.sidebarRailWidth)
        #expect(layout.reservedWidth == Metrics.sidebarRailWidth)
        #expect(layout.delays == .standard)
        #expect(SidebarLayout.Delays.standard == Self.delays)
        #expect(Metrics.sidebarRailItem == Metrics.sidebarRailWidth - 2 * Metrics.md)
    }

    @Test func hoverExpandsOverTheContentAfterTheEnterDelayAndCollapsesAfterTheExitDelay() async {
        let clock = RecordingSleep()
        let layout = SidebarLayout(delays: Self.delays, sleep: clock.sleep)

        layout.setPointerInside(true)
        #expect(layout.isPointerInside)
        #expect(!layout.isExpanded)
        await layout.pendingHover?.value
        #expect(clock.durations == [.milliseconds(120)])
        #expect(layout.isHoverExpanded)
        #expect(layout.isExpanded)
        #expect(layout.isOverlaying)
        #expect(layout.width == Metrics.sidebarWidth)
        #expect(layout.reservedWidth == Metrics.sidebarRailWidth)
        #expect(layout.pendingHover == nil)

        layout.setPointerInside(false)
        #expect(layout.isExpanded)
        await layout.pendingHover?.value
        #expect(clock.durations == [.milliseconds(120), .milliseconds(300)])
        #expect(!layout.isExpanded)
        #expect(layout.width == Metrics.sidebarRailWidth)
    }

    @Test func aRepeatedHoverStateSchedulesNothing() {
        let clock = RecordingSleep()
        let layout = SidebarLayout(sleep: clock.sleep)
        layout.setPointerInside(false)
        #expect(layout.pendingHover == nil)
        #expect(clock.durations.isEmpty)
    }

    @Test func aPointerCrossingTheRailDoesNotExpandIt() async {
        let layout = SidebarLayout(delays: .init(enter: .seconds(30), exit: .seconds(30)))
        layout.setPointerInside(true)
        let entering = layout.pendingHover
        #expect(entering != nil)
        layout.setPointerInside(false)
        #expect(layout.pendingHover == nil)
        await entering?.value
        #expect(!layout.isExpanded)
    }

    @Test func aDelayThatEndedJustBeforeTheExitStillLoses() async {
        let clock = RecordingSleep()
        let layout = SidebarLayout(delays: Self.delays, sleep: clock.sleep)
        layout.setPointerInside(true)
        let entering = layout.pendingHover
        layout.setPointerInside(false)
        await entering?.value
        #expect(clock.durations == [.milliseconds(120)])
        #expect(!layout.isExpanded)
    }

    @Test func aRealDelaySettles() async {
        let layout = SidebarLayout(delays: .init(enter: .zero, exit: .zero))
        layout.setPointerInside(true)
        await layout.pendingHover?.value
        #expect(layout.isExpanded)
    }

    @Test func pinningTakesTheFullWidthAndUnpinningFollowsThePointer() async {
        var saved: [Bool] = []
        let clock = RecordingSleep()
        let layout = SidebarLayout(sleep: clock.sleep, persist: { saved.append($0) })

        layout.togglePin()
        #expect(layout.isPinned)
        #expect(layout.isExpanded)
        #expect(!layout.isOverlaying)
        #expect(layout.width == Metrics.sidebarWidth)
        #expect(layout.reservedWidth == Metrics.sidebarWidth)

        layout.setPointerInside(true)
        await layout.pendingHover?.value
        #expect(!layout.isOverlaying)
        layout.togglePin()
        #expect(!layout.isPinned)
        #expect(layout.isExpanded)
        #expect(layout.isOverlaying)

        layout.setPinned(true)
        layout.setPointerInside(false)
        let leaving = layout.pendingHover
        layout.setPinned(false)
        #expect(layout.pendingHover == nil)
        #expect(!layout.isExpanded)
        await leaving?.value
        #expect(!layout.isExpanded)
        #expect(saved == [true, false, true, false])
    }

    @Test func theDefaultLayoutSavesNowhere() {
        let layout = SidebarLayout(isPinned: true)
        layout.togglePin()
        #expect(!layout.isPinned)
    }

    @Test func thePinIsPersisted() {
        let scratch = ScratchDefaults()
        let preferences = SidebarPreferences(defaults: scratch.defaults)
        #expect(!preferences.keepsSidebarOpen)
        #expect(!SidebarLayout(preferences: preferences).isPinned)

        SidebarLayout(preferences: preferences, delays: Self.delays).setPinned(true)
        #expect(preferences.keepsSidebarOpen)
        #expect(SidebarLayout(preferences: preferences).isPinned)
        #expect(scratch.defaults.bool(forKey: SidebarPreferences.keepOpenKey))

        preferences.save(keepsSidebarOpen: false)
        #expect(!SidebarLayout(preferences: preferences).isPinned)
    }

    @Test func reduceMotionSwitchesWithoutAnimating() {
        #expect(Motion.sidebar(reduceMotion: true) == nil)
        #expect(Motion.sidebar(reduceMotion: false) == Motion.sidebarSpring)
    }

    @Test func railPiecesNameAndToggle() {
        #expect(ProjectBadge.initials(of: "atelier") == "A")
        #expect(ProjectBadge.initials(of: "mission-control") == "MC")
        #expect(ProjectBadge.initials(of: "a b c") == "AB")
        #expect(ProjectBadge.initials(of: "--") == "·")
        #expect(ProjectBadge.initials(of: "") == "·")
        #expect(SidebarPinButton.help(isPinned: false) == "Keep the sidebar open (⌃⌘S)")
        #expect(SidebarPinButton.help(isPinned: true) == "Let the sidebar collapse (⌃⌘S)")
        let layout = SidebarLayout()
        SidebarPinButton(layout: layout).toggle()
        #expect(layout.isPinned)
    }

    @Test func theViewMenuPinsTheShellsSidebar() throws {
        let rig = try ShellRig()
        let shell = AppShell(environment: rig.environment())
        #expect(!shell.sidebar.isPinned)
        let pin = CommandActions(shell: shell).keepSidebarOpen
        #expect(!pin.wrappedValue)
        pin.wrappedValue = true
        #expect(shell.sidebar.isPinned)
        #expect(pin.wrappedValue)
        #expect(SidebarPreferences(defaults: rig.scratch.defaults).keepsSidebarOpen)
        #expect(AppShell(environment: rig.environment()).sidebar.isPinned)
    }
}

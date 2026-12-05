import AppKit
import SwiftUI
import Testing
@testable import MCUI

/// The sidebar's "Lock Octopod" button (LOCK1): in the full sidebar's footer and in the rail.
@MainActor
@Suite(.serialized)
struct LockButtonSnapshotTests {
    let scratch = ScratchDefaults()

    /// The typical model with the app lock offered (applies, on, unlocked).
    func lockable() async -> (AppModel, AppLock) {
        let lock = AppLock(preferences: LockPreferences(defaults: scratch.defaults), authenticator: FakeAuthenticator())
        lock.activate()
        await lock.unlock()
        let model = Models.typical()
        model.appLock = lock
        return (model, lock)
    }

    func sidebar(_ model: AppModel, pinned: Bool) -> some View {
        Sidebar(model: model, hostLabel: "studio.local", layout: SidebarLayout(isPinned: pinned))
            .padding(Metrics.windowInset)
            .background(Palette.canvas)
    }

    @Test(.timeLimit(.minutes(15))) func theFullSidebarShowsLockOctopodAboveThePin() async {
        let (model, lock) = await lockable()
        assertAppearances(of: sidebar(model, pinned: true), size: CGSize(width: 260, height: 760), named: "sidebar-lock-footer")
        withExtendedLifetime(lock) {}
    }

    @Test(.timeLimit(.minutes(15))) func theRailShowsTheLockIcon() async {
        let (model, lock) = await lockable()
        assertAppearances(
            of: sidebar(model, pinned: false), size: CGSize(width: Metrics.sidebarRailWidth + 2 * Metrics.windowInset, height: 760),
            named: "sidebar-lock-rail")
        withExtendedLifetime(lock) {}
    }
}

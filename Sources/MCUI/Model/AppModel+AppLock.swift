import Foundation

/// "Lock Octopod" by hand (LOCK1): ⌃⌘L, the palette's row and the sidebar's button. Offered
/// only while the laptop's app lock applies and is on (`AppLock.canLockNow`).
extension AppModel {
    /// The app can be locked by hand now.
    public var canLockApp: Bool {
        appLock?.canLockNow ?? false
    }

    /// Locks the app; the lock screen does not ask for Touch ID at once. False when there is
    /// nothing to lock.
    @discardableResult
    public func lockApp() -> Bool {
        guard let appLock, appLock.canLockNow else { return false }
        appLock.lockNow()
        return true
    }
}

/// The palette's "Lock Octopod" row, listed once the user types (`PaletteState.ranked`).
public enum AppLockPaletteRow {
    public static let section = "App"
    static let row = PaletteRow(
        id: "app:lock", title: "Lock Octopod", summary: "Hide everything until you unlock", section: section,
        action: .lockApp, caution: nil)
}

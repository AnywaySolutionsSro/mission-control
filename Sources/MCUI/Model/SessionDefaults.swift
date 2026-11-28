import Foundation
import MCProtocol

/// What the New session panel starts with, persisted in `UserDefaults`. Unset or unknown
/// values read as `.rules`, the mode that asks the most.
public struct SessionDefaults: @unchecked Sendable {
    static let permissionModeKey = "MissionControl.sessionPermissionMode"
    static let lastProjectKey = "MissionControl.sessionLastProject"
    static let isolationKey = "MissionControl.sessionIsolation"

    // UserDefaults is documented thread-safe.
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public var permissionMode: PermissionMode {
        defaults.string(forKey: Self.permissionModeKey).flatMap(PermissionMode.init(rawValue:)) ?? .rules
    }

    public func save(permissionMode: PermissionMode) {
        defaults.set(permissionMode.rawValue, forKey: Self.permissionModeKey)
    }

    /// The project the last session was started in, preselected next time.
    public var lastProjectPath: String? {
        defaults.string(forKey: Self.lastProjectKey)
    }

    public func save(lastProjectPath: String) {
        defaults.set(lastProjectPath, forKey: Self.lastProjectKey)
    }

    /// Whether new sessions get their own worktree; unset or unknown reads as `.sameCheckout`.
    public var isolation: SessionIsolation {
        defaults.string(forKey: Self.isolationKey).flatMap(SessionIsolation.init(rawValue:)) ?? .sameCheckout
    }

    public func save(isolation: SessionIsolation) {
        defaults.set(isolation.rawValue, forKey: Self.isolationKey)
    }
}

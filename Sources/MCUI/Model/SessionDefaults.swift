import Foundation
import MCProtocol

/// What the New session panel starts with, persisted in `UserDefaults`. Unset or unknown
/// values read as `.rules`, the mode that asks the most.
public struct SessionDefaults: @unchecked Sendable {
    static let permissionModeKey = "MissionControl.sessionPermissionMode"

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
}

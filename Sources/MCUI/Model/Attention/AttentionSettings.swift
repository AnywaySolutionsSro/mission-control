import Foundation
import MCProtocol
import Observation

/// The attention preferences in `UserDefaults`: which kinds post a macOS notification, and
/// when a quiet working session counts as stuck. Unknown or out-of-range values read as
/// the defaults.
extension AppPreferences {
    static let notifyKindsKey = "MissionControl.attentionNotifyKinds"
    static let stuckMinutesKey = "MissionControl.stuckMinutes"
    public static let stuckMinutesRange = 1...240

    public var notifyKinds: Set<AttentionKind> {
        get {
            guard let names = defaults.array(forKey: Self.notifyKindsKey) as? [String] else {
                return Set(AttentionKind.allCases.filter(\.notifiesByDefault))
            }
            return AttentionKind.kinds(named: names)
        }
        nonmutating set {
            defaults.set(AttentionKind.allCases.filter(newValue.contains).map(\.rawValue), forKey: Self.notifyKindsKey)
        }
    }

    public var stuckMinutes: Int {
        get {
            guard let minutes = defaults.object(forKey: Self.stuckMinutesKey) as? Int,
                  Self.stuckMinutesRange.contains(minutes)
            else { return AttentionQueue.defaultStuckMinutes }
            return minutes
        }
        nonmutating set { defaults.set(newValue, forKey: Self.stuckMinutesKey) }
    }

    /// Where the queue's seen and dismissed marks are kept.
    var attentionMarks: UserDefaultsAttentionMarks {
        UserDefaultsAttentionMarks(defaults: defaults)
    }
}

/// Settings → Notifications: a switch per kind and the stuck threshold. Saved at once.
@MainActor
@Observable
public final class AttentionSettings {
    public private(set) var notifyKinds: Set<AttentionKind> {
        didSet { preferences.notifyKinds = notifyKinds }
    }

    public private(set) var stuckMinutes: Int {
        didSet { preferences.stuckMinutes = stuckMinutes }
    }

    @ObservationIgnored private let preferences: AppPreferences

    public init(preferences: AppPreferences) {
        self.preferences = preferences
        notifyKinds = preferences.notifyKinds
        stuckMinutes = preferences.stuckMinutes
    }

    public func notifies(_ kind: AttentionKind) -> Bool {
        notifyKinds.contains(kind)
    }

    public func setNotifies(_ kind: AttentionKind, _ on: Bool) {
        if on { notifyKinds.insert(kind) } else { notifyKinds.remove(kind) }
    }

    /// Sets the stuck threshold, kept within `AppPreferences.stuckMinutesRange`.
    public func setStuckMinutes(_ minutes: Int) {
        let range = AppPreferences.stuckMinutesRange
        stuckMinutes = min(max(minutes, range.lowerBound), range.upperBound)
    }

    public var stuckInterval: TimeInterval {
        TimeInterval(stuckMinutes * 60)
    }
}

import CryptoKit
import Foundation
import MCProtocol
import Observation

/// Which urgent suggestions were already notified (spec §17.3, ruling R40): at most one
/// notification per item (its id and facts) and one per kind every 24 hours. Kept in
/// `UserDefaults`, so a relaunch does not notify the same item again.
struct SuggestionNoticeLedger: Codable, Equatable, Sendable {
    static let kindWindow: TimeInterval = 24 * 60 * 60
    /// Items are remembered this long, and at most `maxItems` of them.
    static let itemMemory: TimeInterval = 30 * 24 * 60 * 60
    static let maxItems = 256

    /// When each item (`key(_:)`: its id and facts, hashed) was first seen urgent.
    var items: [String: Date] = [:]
    /// When each kind last notified.
    var kinds: [String: Date] = [:]

    /// The urgent items to notify now, each recorded as seen whether it is notified or not:
    /// one the kind's daily limit held back is not notified later, as the feed shows it.
    mutating func admit(_ suggestions: [Suggestion], now: Date) -> [Suggestion] {
        guard now.timeIntervalSince1970.isFinite else { return [] }
        forget(before: now)
        var admitted: [Suggestion] = []
        for item in suggestions.prefix(SuggestionsStore.maxItems) where item.urgency == .urgent {
            let key = Self.key(item)
            guard items[key] == nil else { continue }
            items[key] = now
            let kind = item.kind.rawValue
            if let last = kinds[kind], now.timeIntervalSince(last) < Self.kindWindow, last <= now { continue }
            kinds[kind] = now
            admitted.append(item)
        }
        trim()
        return admitted
    }

    /// An item's key: a SHA-256 of its id and facts, so a stored key is 64 characters
    /// whatever the wire sent.
    static func key(_ item: Suggestion) -> String {
        SHA256.hash(data: Data((item.id + "\u{0}" + item.facts).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Drops items older than `itemMemory`, and any date in the future (a clock set back).
    private mutating func forget(before now: Date) {
        items = items.filter { now.timeIntervalSince($0.value) < Self.itemMemory && $0.value <= now }
        kinds = kinds.filter { $0.value <= now }
    }

    private mutating func trim() {
        guard items.count > Self.maxItems else { return }
        let kept = items.sorted { $0.value > $1.value }.prefix(Self.maxItems)
        items = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }
}

extension AppPreferences {
    static let suggestionNotificationsKey = "MissionControl.suggestionNotifications"
    static let suggestionNoticesKey = "MissionControl.suggestionNotices"
    /// The stored ledger's size limit: anything larger reads as empty.
    static let maxNoticesBytes = 64 << 10

    /// macOS notifications for urgent suggestions; on unless turned off.
    var notifiesSuggestions: Bool {
        get { defaults.object(forKey: Self.suggestionNotificationsKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.suggestionNotificationsKey) }
    }

    /// The notified suggestions; an unreadable or oversized value reads as none.
    var suggestionNotices: SuggestionNoticeLedger {
        get {
            guard let data = defaults.data(forKey: Self.suggestionNoticesKey), data.count <= Self.maxNoticesBytes,
                  let ledger = try? JSONDecoder().decode(SuggestionNoticeLedger.self, from: data)
            else { return SuggestionNoticeLedger() }
            return ledger
        }
        nonmutating set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.suggestionNoticesKey) }
    }
}

/// Settings › Supervisor's "Notify me of urgent suggestions" (on by default), and the
/// ledger that keeps those notifications rare. Without preferences (tests, an unbundled
/// run) both live in memory.
@MainActor
@Observable
public final class SuggestionNoticeSettings {
    public var isOn: Bool {
        didSet { preferences?.notifiesSuggestions = isOn }
    }

    @ObservationIgnored private let preferences: AppPreferences?
    @ObservationIgnored private(set) var ledger: SuggestionNoticeLedger
    @ObservationIgnored var clock: @Sendable () -> Date = { Date() }

    public init(preferences: AppPreferences?) {
        self.preferences = preferences
        isOn = preferences?.notifiesSuggestions ?? true
        ledger = preferences?.suggestionNotices ?? SuggestionNoticeLedger()
    }

    /// The urgent items to notify now (none while the switch is off), recorded as notified.
    func admit(_ items: [Suggestion]) -> [Suggestion] {
        guard isOn else { return [] }
        let before = ledger
        let admitted = ledger.admit(items, now: clock())
        if ledger != before {
            preferences?.suggestionNotices = ledger
        }
        return admitted
    }
}

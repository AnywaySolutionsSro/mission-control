import Foundation

/// The items the user has looked at or dismissed, by `AttentionItem.id`, oldest first.
/// Kept small: only the latest `limit` of each are remembered.
public struct AttentionMarks: Codable, Equatable, Sendable {
    public static let limit = 500
    /// Longer ids are never produced here, so a stored one is refused.
    static let maxIdLength = 256

    public private(set) var seen: [String]
    public private(set) var dismissed: [String]

    public init(seen: [String] = [], dismissed: [String] = []) {
        self.seen = Self.valid(seen)
        self.dismissed = Self.valid(dismissed)
    }

    public func isSeen(_ id: String) -> Bool { seen.contains(id) || dismissed.contains(id) }
    public func isDismissed(_ id: String) -> Bool { dismissed.contains(id) }

    /// A copy with `id` marked seen (moved to the newest end).
    public func markingSeen(_ id: String) -> AttentionMarks {
        AttentionMarks(seen: Self.appending(id, to: seen), dismissed: dismissed)
    }

    public func markingDismissed(_ id: String) -> AttentionMarks {
        AttentionMarks(seen: seen, dismissed: Self.appending(id, to: dismissed))
    }

    private static func appending(_ id: String, to list: [String]) -> [String] {
        list.filter { $0 != id } + [id]
    }

    /// Drops ids that are empty or too long, and all but the newest `limit`.
    private static func valid(_ ids: [String]) -> [String] {
        Array(ids.filter { !$0.isEmpty && $0.utf8.count <= maxIdLength }.suffix(limit))
    }

    private enum CodingKeys: String, CodingKey { case seen, dismissed }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            seen: try container.decodeIfPresent([String].self, forKey: .seen) ?? [],
            dismissed: try container.decodeIfPresent([String].self, forKey: .dismissed) ?? []
        )
    }
}

/// Where the marks are kept between launches.
public protocol AttentionMarksStoring: Sendable {
    func load() -> AttentionMarks
    func save(_ marks: AttentionMarks)
}

/// The marks in `UserDefaults`, as JSON. Anything unreadable reads as no marks.
public struct UserDefaultsAttentionMarks: AttentionMarksStoring, @unchecked Sendable {
    static let key = "MissionControl.attentionMarks"
    /// A stored value larger than this is ignored rather than decoded.
    static let maxBytes = 262_144

    // UserDefaults is documented thread-safe.
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public func load() -> AttentionMarks {
        guard let data = defaults.data(forKey: Self.key), data.count <= Self.maxBytes,
              let marks = try? JSONDecoder().decode(AttentionMarks.self, from: data)
        else { return AttentionMarks() }
        return marks
    }

    public func save(_ marks: AttentionMarks) {
        // Plain arrays of strings always encode.
        defaults.set(try? JSONEncoder().encode(marks), forKey: Self.key)
    }
}

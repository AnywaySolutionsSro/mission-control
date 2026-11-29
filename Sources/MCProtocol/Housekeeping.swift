import Foundation

/// Something AI work left behind on the Studio that the host found: a git worktree, a build
/// folder or a session's scratchpad. The host decides what is safe; a client only shows it.
public struct HousekeepingItem: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable, Hashable, CaseIterable {
        case worktree, buildFolder, scratchpad
        /// A kind from a newer host: shown, never cleaned.
        case unknown

        public init(from decoder: any Decoder) throws {
            self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    /// `<kind>:<path>`: what `cleanUpLeftovers` takes back. The host looks the item up
    /// again by it; a path is never taken from a client.
    public let id: String
    public let kind: Kind
    public let path: String
    public let bytes: Int64
    /// The host's rules allow removing it now (checked again when it is removed).
    public let isSafe: Bool
    /// In a class the automatic clean-up may take when it is turned on.
    public let isAutomatic: Bool
    /// One line: why it is safe to remove, or why it is not.
    public let note: String
    /// The host's cleanup class for it (`appWorktree`, `buildFolder`, `needsReview`, `never`
    /// and so on; new ones may appear). Absent from older hosts. Only shown: `isSafe` and
    /// `isAutomatic` say what may happen, and `isSafe` is false exactly for `never`.
    public let cleanupClass: String?

    public init(
        kind: Kind, path: String, bytes: Int64, isSafe: Bool, isAutomatic: Bool, note: String, cleanupClass: String? = nil
    ) {
        id = kind.rawValue + ":" + path
        self.kind = kind
        self.path = path
        self.bytes = bytes
        self.isSafe = isSafe
        self.isAutomatic = isAutomatic
        self.note = note
        self.cleanupClass = cleanupClass
    }
}

/// Sizes as housekeeping writes them, the same on every Mac and in every locale.
public enum HousekeepingFormat {
    /// "1.5 GB", "320 MB", "12 KB", "0 KB" (decimal units, as Finder counts).
    public static func bytes(_ count: Int64) -> String {
        let value = Double(max(count, 0))
        if value >= 1e9 { return String(format: "%.1f GB", value / 1e9) }
        if value >= 1e6 { return String(format: "%.0f MB", value / 1e6) }
        return String(format: "%.0f KB", value / 1e3)
    }
}

/// A folder whose size is reported only (transcripts, the app's own data): never cleaned.
public struct HousekeepingTotal: Codable, Sendable, Hashable {
    public let label: String
    public let path: String
    public let bytes: Int64

    public init(label: String, path: String, bytes: Int64) {
        self.label = label
        self.path = path
        self.bytes = bytes
    }
}

/// What a clean-up did.
public struct HousekeepingResult: Codable, Sendable, Hashable {
    public let at: Date
    /// Done by the daily scan (the user turned that on), not by a click.
    public let automatic: Bool
    public let freedBytes: Int64
    /// Paths removed.
    public let cleaned: [String]
    /// `path: why not`, one per item that was left alone.
    public let failed: [String]

    public init(at: Date, automatic: Bool, freedBytes: Int64, cleaned: [String], failed: [String]) {
        self.at = at
        self.automatic = automatic
        self.freedBytes = freedBytes
        self.cleaned = cleaned
        self.failed = failed
    }
}

/// The host's latest scan of the Studio's disk for AI leftovers.
public struct HousekeepingReport: Codable, Sendable, Hashable {
    public static let maxItems = 200

    public let scannedAt: Date
    public let volumeTotalBytes: Int64?
    public let volumeFreeBytes: Int64?
    /// Largest first, at most `maxItems`.
    public let items: [HousekeepingItem]
    public let totals: [HousekeepingTotal]
    /// False when the scan ran out of time: sizes are then lower bounds.
    public let isComplete: Bool
    public let lastCleanup: HousekeepingResult?

    public init(
        scannedAt: Date, volumeTotalBytes: Int64?, volumeFreeBytes: Int64?, items: [HousekeepingItem],
        totals: [HousekeepingTotal], isComplete: Bool, lastCleanup: HousekeepingResult?
    ) {
        self.scannedAt = scannedAt
        self.volumeTotalBytes = volumeTotalBytes
        self.volumeFreeBytes = volumeFreeBytes
        self.items = items
        self.totals = totals
        self.isComplete = isComplete
        self.lastCleanup = lastCleanup
    }

    /// What removing every safe item would free.
    public var reclaimableBytes: Int64 {
        items.filter(\.isSafe).reduce(0) { $0 + $1.bytes }
    }
}

import Foundation

/// Something AI work left behind on the Studio that the host found: a git worktree, a build
/// folder or a session's scratchpad. The host decides what is safe; a client only shows it.
public struct HousekeepingItem: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable, Hashable, CaseIterable {
        case worktree, buildFolder, scratchpad
        /// The helper folder of a session the user set aside, which Octopod could not check:
        /// only ever removed on the user's click.
        case helperFolder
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

/// One removal housekeeping made, as its log keeps it (30 days, at most 200).
public struct CleanupRecord: Codable, Sendable, Hashable, Identifiable {
    public enum Outcome: String, Codable, Sendable {
        /// In the Trash: it can be put back.
        case trashed
        /// Deleted for good: something the app made and can make again, or an ended
        /// broker's journal or socket of a session the host no longer has.
        case deleted
        /// A worktree `git worktree remove` took; its commits stay in the branch the note names.
        case removedByGit
        /// Put back from the Trash.
        case restored
        /// An outcome from a newer host: shown, never acted on.
        case unknown

        public init(from decoder: any Decoder) throws {
            self = Outcome(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public let id: UUID
    public let at: Date
    public let path: String
    public let bytes: Int64
    /// The host's cleanup class of what was removed (`buildFolder`, `appWorktree`, …).
    public let cleanupClass: String
    public let outcome: Outcome
    /// Set when trashed: where the item is in the Trash, which is what a restore moves back.
    public let trashPath: String?
    /// One line, e.g. "clean, merged into main".
    public let note: String
    /// Removed by a scheduled run, not by a click.
    public let automatic: Bool
    /// `path` as the user reads it, the host's home shortened to "~". Set by the host on the
    /// records a report carries (never stored in the log); absent from older hosts, where a
    /// client shows `path`.
    public let displayPath: String?
    /// The host says a restore could move it back: it went to the Trash, the Trash path is
    /// kept, and the original path is whole (not cut to the log's limit). Absent (nil) from
    /// older hosts, which a client reads as not restorable.
    public let restorable: Bool?
    /// For a worktree git removed: the branch that holds its commits. Absent from older hosts.
    public let mergedInto: String?
    /// For an item moved to the Trash: the folder's device and inode, which a move to the
    /// Trash keeps. A restore or a deletion acts only on the folder that still has them, so
    /// another folder that took the same name there is never touched. Absent from older
    /// hosts and older records, which a client offers no button for.
    public let trashIdentity: TrashIdentity?

    /// The device and inode of a folder (`stat`'s `st_dev` and `st_ino`).
    public struct TrashIdentity: Codable, Sendable, Hashable {
        public let device: Int64
        public let inode: UInt64

        public init(device: Int64, inode: UInt64) {
            self.device = device
            self.inode = inode
        }
    }

    public init(
        id: UUID = UUID(), at: Date, path: String, bytes: Int64, cleanupClass: String, outcome: Outcome, trashPath: String? = nil,
        note: String, automatic: Bool, displayPath: String? = nil, restorable: Bool? = nil, mergedInto: String? = nil,
        trashIdentity: TrashIdentity? = nil
    ) {
        self.id = id
        self.at = at
        self.path = path
        self.bytes = bytes
        self.cleanupClass = cleanupClass
        self.outcome = outcome
        self.trashPath = trashPath
        self.note = note
        self.automatic = automatic
        self.displayPath = displayPath
        self.restorable = restorable
        self.mergedInto = mergedInto
        self.trashIdentity = trashIdentity
    }

    /// This record with `displayPath`: `path` with `home` (that folder only, not one that
    /// starts alike) shortened to "~". Unchanged when `home` is not an absolute folder.
    public func shown(home: String) -> CleanupRecord {
        guard home.hasPrefix("/"), home.count > 1 else { return self }
        return with(displayPath: path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path)
    }

    /// This record with the host-set fields replaced (nil keeps what it has, except `displayPath`).
    public func with(displayPath: String?, restorable: Bool? = nil, mergedInto: String? = nil) -> CleanupRecord {
        CleanupRecord(
            id: id, at: at, path: path, bytes: bytes, cleanupClass: cleanupClass, outcome: outcome, trashPath: trashPath, note: note,
            automatic: automatic, displayPath: displayPath, restorable: restorable ?? self.restorable,
            mergedInto: mergedInto ?? self.mergedInto, trashIdentity: trashIdentity)
    }
}

/// What a clean-up did.
public struct HousekeepingResult: Codable, Sendable, Hashable {
    /// What started the clean-up.
    public enum Mode: String, Codable, Sendable {
        /// A scheduled run at a quiet moment (or after waiting too long for one).
        case scheduled
        /// A run because free space was under the threshold.
        case lowDisk
        /// The user's click (on the Dashboard or on a proposal).
        case click
        /// A mode from a newer host: shown as nothing in particular.
        case unknown

        public init(from decoder: any Decoder) throws {
            self = Mode(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public let at: Date
    /// Done by a scheduled run, not by a click.
    public let automatic: Bool
    public let freedBytes: Int64
    /// Paths removed: the first ones only when there were many (`cleanedCount` says how many).
    public let cleaned: [String]
    /// `path: why not`, per item that was left alone: the first ones only when there were
    /// many (`failedCount`).
    public let failed: [String]
    /// How many items were removed, and how many left alone. From an older host: as many as listed.
    public let cleanedCount: Int
    public let failedCount: Int
    /// The part of `freedBytes` that went to the Trash: it takes space until the Trash is
    /// emptied. 0 from older hosts.
    public let trashedBytes: Int64
    /// What started it. Nil from older hosts.
    public let mode: Mode?
    /// How many items of each cleanup class were removed (`buildFolder`, `scratchpad`, …;
    /// new ones may appear), over every item, listed or not. Nil from older hosts.
    public let classCounts: [String: Int]?

    public init(
        at: Date, automatic: Bool, freedBytes: Int64, cleaned: [String], failed: [String], trashedBytes: Int64 = 0,
        cleanedCount: Int? = nil, failedCount: Int? = nil, mode: Mode? = nil, classCounts: [String: Int]? = nil
    ) {
        self.cleanedCount = max(cleanedCount ?? 0, cleaned.count)
        self.failedCount = max(failedCount ?? 0, failed.count)
        self.at = at
        self.automatic = automatic
        self.freedBytes = freedBytes
        self.cleaned = cleaned
        self.failed = failed
        self.trashedBytes = trashedBytes
        self.mode = mode
        self.classCounts = classCounts
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        at = try container.decode(Date.self, forKey: .at)
        automatic = try container.decode(Bool.self, forKey: .automatic)
        freedBytes = try container.decode(Int64.self, forKey: .freedBytes)
        cleaned = try container.decode([String].self, forKey: .cleaned)
        failed = try container.decode([String].self, forKey: .failed)
        trashedBytes = try container.decodeIfPresent(Int64.self, forKey: .trashedBytes) ?? 0
        // (Never fewer than are listed, whatever a peer says.)
        cleanedCount = max(try container.decodeIfPresent(Int.self, forKey: .cleanedCount) ?? 0, cleaned.count)
        failedCount = max(try container.decodeIfPresent(Int.self, forKey: .failedCount) ?? 0, failed.count)
        // (Newer fields: one a peer sends malformed reads as absent; the result still reads.)
        mode = (try? container.decodeIfPresent(Mode.self, forKey: .mode)) ?? nil
        classCounts = (try? container.decodeIfPresent([String: Int].self, forKey: .classCounts)) ?? nil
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
    /// The host's log of removals, newest first. Empty from older hosts.
    public let recentCleanups: [CleanupRecord]
    /// What the scan found that is safe but not housekeeping's to take by itself (class
    /// `needsReview`), over every item found, listed or not. 0 from older hosts.
    public let needsReviewBytes: Int64
    /// How many records the host's log holds (30 days, at most 200), however many
    /// `recentCleanups` carries. Nil from older hosts.
    public let cleanupCount: Int?

    public init(
        scannedAt: Date, volumeTotalBytes: Int64?, volumeFreeBytes: Int64?, items: [HousekeepingItem],
        totals: [HousekeepingTotal], isComplete: Bool, lastCleanup: HousekeepingResult?,
        recentCleanups: [CleanupRecord] = [], needsReviewBytes: Int64 = 0, cleanupCount: Int? = nil
    ) {
        self.scannedAt = scannedAt
        self.volumeTotalBytes = volumeTotalBytes
        self.volumeFreeBytes = volumeFreeBytes
        self.items = items
        self.totals = totals
        self.isComplete = isComplete
        self.lastCleanup = lastCleanup
        self.recentCleanups = recentCleanups
        self.needsReviewBytes = needsReviewBytes
        self.cleanupCount = cleanupCount
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        scannedAt = try container.decode(Date.self, forKey: .scannedAt)
        volumeTotalBytes = try container.decodeIfPresent(Int64.self, forKey: .volumeTotalBytes)
        volumeFreeBytes = try container.decodeIfPresent(Int64.self, forKey: .volumeFreeBytes)
        items = try container.decode([HousekeepingItem].self, forKey: .items)
        totals = try container.decode([HousekeepingTotal].self, forKey: .totals)
        isComplete = try container.decode(Bool.self, forKey: .isComplete)
        lastCleanup = try container.decodeIfPresent(HousekeepingResult.self, forKey: .lastCleanup)
        recentCleanups = try container.decodeIfPresent([CleanupRecord].self, forKey: .recentCleanups) ?? []
        needsReviewBytes = try container.decodeIfPresent(Int64.self, forKey: .needsReviewBytes) ?? 0
        cleanupCount = (try? container.decodeIfPresent(Int.self, forKey: .cleanupCount)) ?? nil
    }

    /// What removing every safe item would free.
    public var reclaimableBytes: Int64 {
        items.filter(\.isSafe).reduce(0) { $0 + $1.bytes }
    }
}

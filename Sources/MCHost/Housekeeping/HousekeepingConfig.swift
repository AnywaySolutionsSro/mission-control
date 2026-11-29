import Foundation

/// The user's housekeeping settings (Settings › Projects › Housekeeping). On by default: a
/// config file without them (`HostConfig.housekeeping == nil`) means `standard`, and a
/// stored `cleansAutomatically: false` stays off.
///
/// Numbers are kept in their range wherever settings are made or read: one out of range
/// moves to the nearest end. Folder rows (`exclusions`, `buildFolderProjects`) are full
/// paths (`HousekeepingRows.isRow`). Reading a file expands `~/…` and fails on any other
/// row that is not one, or on more than 50 rows, as on a value of the wrong type: a stored
/// row is never dropped silently. `init` (code, and `normalized`) drops such rows.
/// `problem` names what Settings must fix before saving.
public struct HousekeepingConfig: Codable, Sendable, Equatable {
    public static let intervalHoursRange = 1...24
    public static let lowDiskGBRange = 1...1_000
    public static let daysRange = 1...90
    /// The most rows in each folder list.
    public static let maxExclusions = 50
    /// The longest folder row, in bytes (`PATH_MAX`).
    public static let maxExclusionBytes = 1_024
    public static let standard = HousekeepingConfig()
    /// The decoder `userInfo` key for the home folder `~/…` rows open into (the process's
    /// home when absent; tests give one).
    public static let homeKey = CodingUserInfoKey(rawValue: "housekeepingHome")!

    /// Whether a scheduled run removes the automatic classes by itself.
    public var cleansAutomatically: Bool
    /// Between regular runs.
    public var intervalHours: Int
    /// Free space under this many GB (10^9 bytes) is low disk; nil is the automatic
    /// threshold, the larger of 10 GB and 5% of the volume.
    public var lowDiskGB: Int?
    /// A scratchpad is automatic once nothing in it changed for this long.
    public var scratchpadDays: Int
    /// A build folder of a project's own checkout (or a worktree the user made) is
    /// automatic once the checkout was quiet this long, and only in a checkout where
    /// Octopod ran a session lately or one under `buildFolderProjects`. An app worktree's
    /// stays a day.
    public var buildFolderDays: Int
    /// The folders housekeeping never touches, as absolute paths: anything under one, or
    /// holding one, is in the `never` class (`LeftoverScanner.isExcluded`).
    public var exclusions: [String]
    /// Folders whose checkouts' build folders may go by themselves even when Octopod ran
    /// no session there lately (a project the user only runs, never edits, is not listed).
    public var buildFolderProjects: [String]

    public init(
        cleansAutomatically: Bool = true, intervalHours: Int = 6, lowDiskGB: Int? = nil, scratchpadDays: Int = 7,
        buildFolderDays: Int = 7, exclusions: [String] = [], buildFolderProjects: [String] = []
    ) {
        self.cleansAutomatically = cleansAutomatically
        self.intervalHours = Self.clamped(intervalHours, to: Self.intervalHoursRange)
        self.lowDiskGB = lowDiskGB.map { Self.clamped($0, to: Self.lowDiskGBRange) }
        self.scratchpadDays = Self.clamped(scratchpadDays, to: Self.daysRange)
        self.buildFolderDays = Self.clamped(buildFolderDays, to: Self.daysRange)
        self.exclusions = HousekeepingRows.kept(exclusions)
        self.buildFolderProjects = HousekeepingRows.kept(buildFolderProjects)
    }

    /// A file written before a setting existed gets its standard value.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let home = decoder.userInfo[Self.homeKey] as? String ?? NSHomeDirectory()
        func rows(_ key: CodingKeys) throws -> [String] {
            let stored = try container.decodeIfPresent([String].self, forKey: key) ?? []
            guard let rows = HousekeepingRows.read(stored, home: home) else {
                throw DecodingError.dataCorruptedError(
                    forKey: key, in: container, debugDescription: "a folder row is not a full path, or there are over 50")
            }
            return rows
        }
        let standard = Self.standard
        self.init(
            cleansAutomatically: try container.decodeIfPresent(Bool.self, forKey: .cleansAutomatically) ?? standard.cleansAutomatically,
            intervalHours: try container.decodeIfPresent(Int.self, forKey: .intervalHours) ?? standard.intervalHours,
            lowDiskGB: try container.decodeIfPresent(Int.self, forKey: .lowDiskGB),
            scratchpadDays: try container.decodeIfPresent(Int.self, forKey: .scratchpadDays) ?? standard.scratchpadDays,
            buildFolderDays: try container.decodeIfPresent(Int.self, forKey: .buildFolderDays) ?? standard.buildFolderDays,
            exclusions: try rows(.exclusions), buildFolderProjects: try rows(.buildFolderProjects))
    }

    /// The same settings with every value in its range (fields can be edited in place).
    var normalized: HousekeepingConfig {
        HousekeepingConfig(
            cleansAutomatically: cleansAutomatically, intervalHours: intervalHours, lowDiskGB: lowDiskGB,
            scratchpadDays: scratchpadDays, buildFolderDays: buildFolderDays, exclusions: exclusions,
            buildFolderProjects: buildFolderProjects)
    }

    /// What to fix before saving, in a line for Settings, or nil.
    public var problem: String? {
        if !Self.intervalHoursRange.contains(intervalHours) { return "The scan interval must be from 1 to 24 hours." }
        if let lowDiskGB, !Self.lowDiskGBRange.contains(lowDiskGB) { return "The low-disk threshold must be from 1 to 1000 GB." }
        if !Self.daysRange.contains(scratchpadDays) || !Self.daysRange.contains(buildFolderDays) {
            return "Scratchpad and build-folder ages must be from 1 to 90 days."
        }
        if exclusions.count > Self.maxExclusions || buildFolderProjects.count > Self.maxExclusions {
            return "Each folder list holds at most 50 folders."
        }
        return (exclusions + buildFolderProjects).lazy.compactMap(Self.exclusionProblem).first
    }

    /// Why `raw` cannot be a folder row, or nil when it can.
    public static func exclusionProblem(_ raw: String) -> String? {
        if raw.allSatisfy(\.isWhitespace) { return "Type a folder first." }
        return HousekeepingRows.isRow(raw) ? nil : "A folder here is a full path that starts with “/”."
    }

    /// The exclusions that can matter to a scan over `scope` (`HousekeepingRows.within`).
    func within(_ scope: DiskScope, volumes: String = HousekeepingRows.volumes) -> [String] {
        HousekeepingRows.within(exclusions, roots: HousekeepingRows.roots(of: scope), volumes: volumes)
    }

    /// Free space under this is low disk: the setting, or the automatic threshold.
    func lowDiskBytes(totalBytes: Int64?) -> Int64 {
        guard let lowDiskGB else { return HousekeepingSchedule.lowDiskThreshold(totalBytes: totalBytes) }
        return Int64(Self.clamped(lowDiskGB, to: Self.lowDiskGBRange)) * 1_000_000_000
    }

    private static func clamped(_ value: Int, to range: ClosedRange<Int>) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }
}

extension HostConfig {
    /// The housekeeping settings in force: the stored ones, in range, or `standard` (on)
    /// when the file has none.
    public var effectiveHousekeeping: HousekeepingConfig {
        housekeeping?.normalized ?? .standard
    }
}

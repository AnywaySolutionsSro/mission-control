import Foundation

/// The user's housekeeping settings (Settings › Projects › Housekeeping). On by default: a
/// config file without them (`HostConfig.housekeeping == nil`) means `standard`, and a
/// stored `cleansAutomatically: false` stays off.
///
/// Numbers are kept in their range wherever settings are made or read: one out of range
/// moves to the nearest end. Folder rows (`exclusions`, `buildFolderProjects`) are full
/// paths (`HousekeepingRows.isRow`). Reading a file expands `~/…` and keeps any other
/// row as stored, even one that is not a full path, or more than 50: such a file is
/// `damaged`, and the settings in force are then fail-closed (`HostConfig.effectiveHousekeeping`):
/// no automatic clean-up, and a damaged "Never touch" list excludes everything. Nothing
/// else in the host is affected. `init` (code) drops such rows. `problem` names what
/// Settings must fix before saving.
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
            HousekeepingRows.read(try container.decodeIfPresent([String].self, forKey: key) ?? [], home: home)
        }
        let standard = Self.standard
        let exclusions = try rows(.exclusions)
        let buildFolderProjects = try rows(.buildFolderProjects)
        self.init(
            cleansAutomatically: try container.decodeIfPresent(Bool.self, forKey: .cleansAutomatically) ?? standard.cleansAutomatically,
            intervalHours: try container.decodeIfPresent(Int.self, forKey: .intervalHours) ?? standard.intervalHours,
            lowDiskGB: try container.decodeIfPresent(Int.self, forKey: .lowDiskGB),
            scratchpadDays: try container.decodeIfPresent(Int.self, forKey: .scratchpadDays) ?? standard.scratchpadDays,
            buildFolderDays: try container.decodeIfPresent(Int.self, forKey: .buildFolderDays) ?? standard.buildFolderDays,
            exclusions: exclusions, buildFolderProjects: buildFolderProjects)
        // (As stored: a row `init` would drop stays, so that it is seen and fixed.)
        self.exclusions = exclusions
        self.buildFolderProjects = buildFolderProjects
    }

    /// The first stored row that is not a full path, or a list of over 50, said for
    /// Settings; nil when both lists are sound.
    public var damage: String? {
        if let row = (exclusions + buildFolderProjects).first(where: { !HousekeepingRows.isRow($0) }) { return "“\(row)”" }
        if exclusions.count > Self.maxExclusions || buildFolderProjects.count > Self.maxExclusions { return "a list of over 50 folders" }
        return nil
    }

    /// The settings in force: every value in range; with a damaged file, no automatic
    /// clean-up, and a damaged "Never touch" list that excludes everything ("/"), so that
    /// not even the user's click removes what the list may have meant to keep.
    var inForce: HousekeepingConfig {
        var kept = normalized
        guard damage != nil else { return kept }
        kept.cleansAutomatically = false
        let exclusionsDamaged = exclusions.count > Self.maxExclusions || !exclusions.allSatisfy(HousekeepingRows.isRow)
        if exclusionsDamaged { kept.exclusions = ["/"] }
        return kept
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
    /// The housekeeping settings in force: the stored ones, in range (fail-closed when
    /// `damage` says the file holds a row it cannot use), or `standard` (on) when the file
    /// has none.
    public var effectiveHousekeeping: HousekeepingConfig {
        housekeeping?.inForce ?? .standard
    }
}

import Foundation

/// The user's housekeeping settings (Settings › Projects › Housekeeping). On by default: a
/// config file without them (`HostConfig.housekeeping == nil`) means `standard`, and a
/// stored `cleansAutomatically: false` stays off.
///
/// Every value is kept in its range wherever one is made or read (`init`, decoding): a
/// number out of range is moved to the nearest end, and a "Never touch" row that is not
/// a full path (`isExclusion`) is dropped, as are duplicates and rows past the 50th.
/// `problem` names what Settings must fix before saving, so nothing is changed silently
/// there.
public struct HousekeepingConfig: Codable, Sendable, Equatable {
    public static let intervalHoursRange = 1...24
    public static let lowDiskGBRange = 1...1_000
    public static let daysRange = 1...90
    public static let maxExclusions = 50
    /// The longest "Never touch" row, in bytes (`PATH_MAX`).
    public static let maxExclusionBytes = 1_024
    public static let standard = HousekeepingConfig()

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
    /// automatic once the checkout was quiet this long. An app worktree's stays a day.
    public var buildFolderDays: Int
    /// The folders housekeeping never touches, as absolute paths: anything under one, or
    /// holding one, is in the `never` class (`LeftoverScanner.isExcluded`).
    public var exclusions: [String]

    public init(
        cleansAutomatically: Bool = true, intervalHours: Int = 6, lowDiskGB: Int? = nil, scratchpadDays: Int = 7,
        buildFolderDays: Int = 7, exclusions: [String] = []
    ) {
        self.cleansAutomatically = cleansAutomatically
        self.intervalHours = Self.clamped(intervalHours, to: Self.intervalHoursRange)
        self.lowDiskGB = lowDiskGB.map { Self.clamped($0, to: Self.lowDiskGBRange) }
        self.scratchpadDays = Self.clamped(scratchpadDays, to: Self.daysRange)
        self.buildFolderDays = Self.clamped(buildFolderDays, to: Self.daysRange)
        var seen = Set<String>()
        self.exclusions = Array(exclusions.filter { Self.isExclusion($0) && seen.insert($0).inserted }.prefix(Self.maxExclusions))
    }

    /// A file written before a setting existed gets its standard value.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let standard = Self.standard
        self.init(
            cleansAutomatically: try container.decodeIfPresent(Bool.self, forKey: .cleansAutomatically) ?? standard.cleansAutomatically,
            intervalHours: try container.decodeIfPresent(Int.self, forKey: .intervalHours) ?? standard.intervalHours,
            lowDiskGB: try container.decodeIfPresent(Int.self, forKey: .lowDiskGB),
            scratchpadDays: try container.decodeIfPresent(Int.self, forKey: .scratchpadDays) ?? standard.scratchpadDays,
            buildFolderDays: try container.decodeIfPresent(Int.self, forKey: .buildFolderDays) ?? standard.buildFolderDays,
            exclusions: try container.decodeIfPresent([String].self, forKey: .exclusions) ?? [])
    }

    /// The same settings with every value in its range (fields can be edited in place).
    var normalized: HousekeepingConfig {
        HousekeepingConfig(
            cleansAutomatically: cleansAutomatically, intervalHours: intervalHours, lowDiskGB: lowDiskGB,
            scratchpadDays: scratchpadDays, buildFolderDays: buildFolderDays, exclusions: exclusions)
    }

    /// What to fix before saving, in a line for Settings, or nil.
    public var problem: String? {
        if !Self.intervalHoursRange.contains(intervalHours) { return "The scan interval must be from 1 to 24 hours." }
        if let lowDiskGB, !Self.lowDiskGBRange.contains(lowDiskGB) { return "The low-disk threshold must be from 1 to 1000 GB." }
        if !Self.daysRange.contains(scratchpadDays) || !Self.daysRange.contains(buildFolderDays) {
            return "Scratchpad and build-folder ages must be from 1 to 90 days."
        }
        if exclusions.count > Self.maxExclusions { return "“Never touch” holds at most 50 folders." }
        return exclusions.lazy.compactMap(Self.exclusionProblem).first
    }

    /// Why `raw` cannot be a "Never touch" row, or nil when it can.
    public static func exclusionProblem(_ raw: String) -> String? {
        if raw.allSatisfy(\.isWhitespace) { return "Type a folder first." }
        return isExclusion(raw) ? nil : "A folder to never touch is a full path that starts with “/”."
    }

    /// A full path: starts with "/", has no "." or ".." part and no control character, and
    /// fits in `maxExclusionBytes`.
    static func isExclusion(_ raw: String) -> Bool {
        guard raw.hasPrefix("/"), raw.utf8.count <= maxExclusionBytes,
              !raw.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return false }
        return !raw.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }

    /// The exclusions that can matter to a scan over `scope`: those in it or around a part
    /// of it, as written or by where they really are. One that cannot lead into the scope
    /// (`/etc`) is dropped; one not made yet is kept, so that it holds the moment it is
    /// made. A row under `/Volumes` or `/Network` is only compared as written: resolving it
    /// could wait on a disk that does not answer, and this runs on the engine.
    func within(_ scope: DiskScope) -> [String] {
        let roots = [scope.home, scope.scratchRoot, scope.appSupport] + scope.projects
        func touches(_ path: String) -> Bool {
            path == "/" || roots.contains { DiskScope.isInside(path, $0) || DiskScope.isInside($0, path) }
        }
        return exclusions.filter { raw in
            if touches(raw) { return true }
            guard !Self.mountRoots.contains(where: { raw.hasPrefix($0) }) else { return false }
            return touches(DiskScope.canonical(raw))
        }
    }

    static let mountRoots = ["/Volumes/", "/Network/"]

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

import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The housekeeping settings: on by default, every value kept in its range, and the
/// "Never touch" folders honoured by every scan.
@Suite struct HousekeepingConfigTests {
    func decode(_ json: String) throws -> HousekeepingConfig {
        try JSONDecoder().decode(HousekeepingConfig.self, from: Data(json.utf8))
    }

    func config(interval: Int = 6, lowDisk: Int? = nil, days: Int = 7, exclusions: [String] = []) -> HousekeepingConfig {
        HousekeepingConfig(intervalHours: interval, lowDiskGB: lowDisk, scratchpadDays: days, buildFolderDays: days, exclusions: exclusions)
    }

    /// A scope over a temporary home, with one project in it.
    func withScope(_ body: (DiskScope, String) throws -> Void) throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("hk-config-" + UUID().uuidString).path
        defer { try? FileManager.default.removeItem(atPath: base) }
        for folder in ["/home/code/app", "/app-data", "/scratch"] {
            try FileManager.default.createDirectory(atPath: base + folder, withIntermediateDirectories: true)
        }
        let scope = DiskScope(home: base + "/home", projects: [base + "/home/code/app"], appSupport: base + "/app-data", scratchRoot: base + "/scratch")
        try body(scope, DiskScope.canonical(base))
    }

    @Test func noStoredConfigMeansOn() {
        #expect(HostConfig(projectRoots: [], ntfy: .generate(), claudePath: "/c", tmuxPath: "/t").effectiveHousekeeping.cleansAutomatically)
        #expect(HousekeepingConfig.standard == HousekeepingConfig())
        let standard = HousekeepingConfig.standard
        #expect(standard.cleansAutomatically && standard.intervalHours == 6 && standard.lowDiskGB == nil)
        #expect(standard.scratchpadDays == 7 && standard.buildFolderDays == 7 && standard.exclusions.isEmpty && standard.problem == nil)
    }

    @Test func aStoredOffStaysOff() throws {
        #expect(try decode(#"{"cleansAutomatically":false}"#).cleansAutomatically == false)
        var host = HostConfig(projectRoots: [], ntfy: .generate(), claudePath: "/c", tmuxPath: "/t")
        host.housekeeping = try decode(#"{"cleansAutomatically":false}"#)
        let read = try JSONDecoder().decode(HostConfig.self, from: try JSONEncoder().encode(host))
        #expect(read.effectiveHousekeeping.cleansAutomatically == false)
    }

    @Test func anOlderFileGetsTheStandardValuesForNewFields() throws {
        let old = try decode(#"{"cleansAutomatically":true}"#)
        #expect(old.intervalHours == 6)
        #expect(old == HousekeepingConfig.standard)
        #expect(try decode("{}") == HousekeepingConfig.standard)
        // What is written reads back the same, the automatic threshold included.
        let edited = config(interval: 3, lowDisk: 25, days: 2, exclusions: ["/Users/someone/keep"])
        #expect(try JSONDecoder().decode(HousekeepingConfig.self, from: JSONEncoder().encode(edited)) == edited)
        #expect(try JSONDecoder().decode(HousekeepingConfig.self, from: JSONEncoder().encode(HousekeepingConfig.standard)).lowDiskGB == nil)
        // A shape that is not the settings' fails to load rather than reading as something else.
        #expect(throws: (any Error).self) { try decode(#"{"intervalHours":"six"}"#) }
    }

    @Test func valuesAreClampedAndBadExclusionsDropped() throws {
        #expect(config(interval: 0).intervalHours == 1)
        #expect(config(interval: 25).intervalHours == 24 && config(interval: .min).intervalHours == 1 && config(interval: .max).intervalHours == 24)
        #expect(config(days: 0).scratchpadDays == 1 && config(days: 91).buildFolderDays == 90 && config(days: -5).buildFolderDays == 1)
        #expect(config(lowDisk: 0).lowDiskGB == 1 && config(lowDisk: .max).lowDiskGB == 1_000)
        try withScope { scope, _ in
            #expect(config(exclusions: ["relative", "/etc"]).within(scope).isEmpty)
        }
        // Rows that are not a full path are dropped where the file is read.
        let hostile = ["", "   ", "relative", "~/x", "/a/../b", "/a/./b", "/a\u{0}b", "/a\nb", "/" + String(repeating: "x", count: 1_100), "/keep", "/keep"]
        #expect(config(exclusions: hostile).exclusions == ["/keep"])
        #expect(try decode(#"{"exclusions":["relative","/fine/é 🙂","-x"]}"#).exclusions == ["/fine/é 🙂"])
        let many = (0..<80).map { "/folder/\($0)" }
        #expect(config(exclusions: many).exclusions == Array(many.prefix(50)))
        // Values edited in place are clamped again where they are used.
        var edited = HousekeepingConfig.standard
        edited.intervalHours = 0
        edited.exclusions = ["relative"]
        var host = HostConfig(projectRoots: [], ntfy: .generate(), claudePath: "/c", tmuxPath: "/t")
        host.housekeeping = edited
        #expect(host.effectiveHousekeeping.intervalHours == 1 && host.effectiveHousekeeping.exclusions.isEmpty)
    }

    @Test func theProblemNamesWhatToFixBeforeSaving() {
        var edited = HousekeepingConfig.standard
        edited.intervalHours = 0
        #expect(edited.problem == "The scan interval must be from 1 to 24 hours.")
        edited = .standard
        edited.lowDiskGB = 0
        #expect(edited.problem == "The low-disk threshold must be from 1 to 1000 GB.")
        edited = .standard
        edited.scratchpadDays = 91
        #expect(edited.problem == "Scratchpad and build-folder ages must be from 1 to 90 days.")
        edited = .standard
        edited.buildFolderDays = 0
        #expect(edited.problem == "Scratchpad and build-folder ages must be from 1 to 90 days.")
        edited = .standard
        edited.exclusions = (0...50).map { "/folder/\($0)" }
        #expect(edited.problem == "“Never touch” holds at most 50 folders.")
        for row in ["", "relative", "/a/../b", "/a\tb"] {
            edited.exclusions = ["/fine", row]
            #expect(edited.problem != nil)
        }
        #expect(HousekeepingConfig.exclusionProblem("  ") == "Type a folder first.")
        #expect(HousekeepingConfig.exclusionProblem("code/app") == "A folder to never touch is a full path that starts with “/”.")
        #expect(HousekeepingConfig.exclusionProblem("/a/../b") == "A folder to never touch is a full path that starts with “/”.")
        #expect(HousekeepingConfig.exclusionProblem("/Users/someone/keep") == nil)
    }

    @Test func anExclusionCountsOnlyInOrAroundTheFoldersHousekeepingLooksAt() throws {
        try withScope { scope, base in
            let kept = config(exclusions: [base + "/home/code/app/vendor", base + "/home", base, "/", base + "/home/not-yet-made", "/etc", "/usr/share"])
            // In the scope, holding a part of it (so excluding all under it), or not made yet: kept.
            #expect(kept.within(scope) == [base + "/home/code/app/vendor", base + "/home", base, "/", base + "/home/not-yet-made"])
            // Through a link, by where it leads; on a mounted disk, only as written.
            try FileManager.default.createSymbolicLink(atPath: base + "/link", withDestinationPath: base + "/home/code")
            let linked = config(exclusions: [base + "/link/app", base + "/link-gone/app", "/Volumes/NoSuchDisk/app"])
            #expect(linked.within(scope) == [base + "/link/app"])
            let external = DiskScope(home: scope.home, projects: ["/Volumes/Work/src"], appSupport: scope.appSupport, scratchRoot: scope.scratchRoot)
            #expect(config(exclusions: ["/Volumes/Work/src/vendor", "/Volumes/Other"]).within(external) == ["/Volumes/Work/src/vendor"])
        }
    }

    @Test func theLowDiskThresholdIsTheSettingOrTheAutomaticOne() {
        #expect(config().lowDiskBytes(totalBytes: 1_000_000_000_000) == 50_000_000_000)
        #expect(config().lowDiskBytes(totalBytes: nil) == 10_000_000_000)
        #expect(config(lowDisk: 25).lowDiskBytes(totalBytes: 1_000_000_000_000) == 25_000_000_000)
        var edited = config()
        edited.lowDiskGB = .max
        #expect(edited.lowDiskBytes(totalBytes: nil) == 1_000_000_000_000)
    }
}

/// The settings at work in the engine.
@Suite struct HousekeepingSettingsEngineTests {
    @Test func anExclusionCoversItsSubtree() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        for path in [r.scratchpad, r.userBuild] { try r.folder(path) }
        r.age(r.project)
        // A build folder under an excluded project is never removed, nor its scratchpad.
        await r.start(housekeeping: HousekeepingConfig(exclusions: [r.project, "/etc"]))
        await r.tick(after: 601)
        #expect(r.exists(r.userBuild) && r.exists(r.scratchpad) && r.trash.withLock { $0 }.isEmpty)
        let report = try #require(await r.h.engine.lastReport())
        let build = try #require(report.items.first { $0.path == r.userBuild })
        #expect(!build.isSafe && !build.isAutomatic && build.cleanupClass == "never" && build.note == LeftoverScanner.excludedNote)
        #expect(report.items.first { $0.path == r.scratchpad }?.cleanupClass == "never")
        // Nor does the user's click take it.
        _ = await r.h.engine.handleHousekeeping(.cleanUpLeftovers(ids: report.items.map(\.id)))
        #expect(r.exists(r.userBuild) && r.exists(r.scratchpad))
    }

    @Test func theAgesComeFromTheSettings() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        for path in [r.scratchpad, r.userBuild] { try r.folder(path) }
        r.age(r.project)
        // Everything is a month old: 60 days keeps both, with notes that say so.
        await r.start(housekeeping: HousekeepingConfig(scratchpadDays: 60, buildFolderDays: 60))
        await r.tick(after: 601)
        #expect(r.exists(r.userBuild) && r.exists(r.scratchpad))
        let report = try #require(await r.h.engine.lastReport())
        #expect(report.items.first { $0.path == r.userBuild }?.cleanupClass == "needsReview")
        #expect(report.items.first { $0.path == r.scratchpad }?.note == "used in the last 60 days")
    }

    @Test func savingWritesTheWholeConfigAndReschedules() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        await r.start(housekeeping: HousekeepingConfig(lowDiskGB: 100))
        await r.tick(after: 601)
        let first = try #require(await r.h.engine.lastReport()).scannedAt
        // Low disk by the setting (100 GB), not by the automatic 50 GB: a run at once.
        r.free.withLock { $0 = 80_000_000_000 }
        await r.tick(after: 3_601)
        let lowDisk = try #require(await r.h.engine.lastReport()).scannedAt
        #expect(lowDisk > first)
        r.free.withLock { $0 = 500_000_000_000 }
        // A one-hour interval is saved: the next run is an hour from the tick that sees it, not six.
        var config = r.h.config
        config.housekeeping = HousekeepingConfig(intervalHours: 1, lowDiskGB: 100)
        await r.h.engine.reconfigure(config, notifier: nil)
        await r.tick(after: 60)
        #expect(try #require(await r.h.engine.lastReport()).scannedAt == lowDisk)
        await r.tick(after: 3_540)
        #expect(try #require(await r.h.engine.lastReport()).scannedAt == lowDisk)
        await r.tick(after: 61)
        #expect(try #require(await r.h.engine.lastReport()).scannedAt > lowDisk)
        // The same interval saved again does not start the schedule again.
        let third = try #require(await r.h.engine.lastReport()).scannedAt
        await r.tick(after: 3_000)
        await r.h.engine.reconfigure(config, notifier: nil)
        await r.tick(after: 601)
        #expect(try #require(await r.h.engine.lastReport()).scannedAt > third)
    }
}

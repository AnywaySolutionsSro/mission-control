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
        let many = (0..<80).map { "/folder/\($0)" }
        #expect(config(exclusions: many).exclusions == Array(many.prefix(50)))
        // Values edited in place are clamped again where they are used.
        var edited = HousekeepingConfig.standard
        edited.intervalHours = 0
        edited.exclusions = ["relative"]
        var host = HostConfig(projectRoots: [], ntfy: .generate(), claudePath: "/c", tmuxPath: "/t")
        host.housekeeping = edited
        #expect(host.effectiveHousekeeping.intervalHours == 1)
        // (A row that is not a full path holds housekeeping back: see `aStoredRowThatIsNotAFullPathHoldsHousekeepingBackOnly`.)
        #expect(host.effectiveHousekeeping.exclusions == ["/"] && !host.effectiveHousekeeping.cleansAutomatically)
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
        #expect(edited.problem == "Each folder list holds at most 50 folders.")
        edited = .standard
        edited.buildFolderProjects = (0...50).map { "/folder/\($0)" }
        #expect(edited.problem == "Each folder list holds at most 50 folders.")
        for row in ["", "relative", "/a/../b", "/a\tb"] {
            edited.exclusions = ["/fine", row]
            edited.buildFolderProjects = []
            #expect(edited.problem != nil)
            edited.exclusions = []
            edited.buildFolderProjects = [row]
            #expect(edited.problem != nil)
        }
        #expect(HousekeepingConfig.exclusionProblem("  ") == "Type a folder first.")
        #expect(HousekeepingConfig.exclusionProblem("code/app") == "A folder here is a full path that starts with “/”.")
        #expect(HousekeepingConfig.exclusionProblem("/a/../b") == "A folder here is a full path that starts with “/”.")
        #expect(HousekeepingConfig.exclusionProblem("/Users/someone/keep") == nil)
    }

    @Test func aStoredRowThatIsNotAFullPathHoldsHousekeepingBackOnly() throws {
        let decoder = JSONDecoder()
        decoder.userInfo[HousekeepingConfig.homeKey] = "/Users/someone"
        func read(_ json: String) throws -> HousekeepingConfig { try decoder.decode(HousekeepingConfig.self, from: Data(json.utf8)) }
        // `~` opens into the home folder.
        let opened = try read(#"{"exclusions":["~/code/keep","~","/fine/é 🙂","/fine/é 🙂"],"buildFolderProjects":["~/code/site"]}"#)
        #expect(opened.exclusions == ["/Users/someone/code/keep", "/Users/someone", "/fine/é 🙂"])
        #expect(opened.buildFolderProjects == ["/Users/someone/code/site"] && opened.damage == nil)
        var host = HostConfig(projectRoots: [], ntfy: .generate(), claudePath: "/c", tmuxPath: "/t")
        // Any other bad row is kept as stored and said; nothing else is lost.
        let long = "/" + String(repeating: "x", count: 1_100)
        for row in ["relative", "", "-x", "/a/../b", "~user/x", "/a\nb", long] {
            let never = try read(String(data: try JSONEncoder().encode(["exclusions": ["/keep", row]]), encoding: .utf8)!)
            #expect(never.exclusions == ["/keep", row] && never.damage == "“\(row)”")
            host.housekeeping = never
            // In force: no automatic clean-up, and a damaged "Never touch" covers everything.
            #expect(!host.effectiveHousekeeping.cleansAutomatically && host.effectiveHousekeeping.exclusions == ["/"])
            let marked = try read(String(data: try JSONEncoder().encode(["buildFolderProjects": [row], "exclusions": ["/keep"]]), encoding: .utf8)!)
            host.housekeeping = marked
            #expect(marked.damage != nil && !host.effectiveHousekeeping.cleansAutomatically)
            #expect(host.effectiveHousekeeping.exclusions == ["/keep"] && host.effectiveHousekeeping.buildFolderProjects.isEmpty)
        }
        let many = try read(String(data: try JSONEncoder().encode(["exclusions": (0...50).map { "/folder/\($0)" }]), encoding: .utf8)!)
        #expect(many.exclusions.count == 51 && many.damage == "a list of over 50 folders")
        host.housekeeping = many
        #expect(host.effectiveHousekeeping.exclusions == ["/"] && !host.effectiveHousekeeping.cleansAutomatically)
        // Without a home given, a `~` row stays as written: damage, so nothing is cleaned on its account.
        let homeless = try decode(#"{"exclusions":["~/x", "~"]}"#)
        #expect(homeless.exclusions == ["~/x", "~"])
        #expect(homeless.damage == "“~/x”")
        #expect(homeless.inForce.exclusions == ["/"] && !homeless.inForce.cleansAutomatically)
    }

    @Test func rowsOnAMountedDiskAreComparedAsWrittenTidiedAndWithoutCase() throws {
        try withScope { scope, base in
            let external = DiskScope(home: scope.home, projects: ["/Volumes/Work/src"], appSupport: scope.appSupport, scratchRoot: scope.scratchRoot)
            let rows = ["/Volumes/Work/", "/Volumes//Work/src", "/Volumes/work/src", "/Volumes/WORK/other", "/Volumes/Other/src", "/Network/x", "/Volumes/"]
            // The same mount as a root: kept, however it is spelled; another mount: dropped.
            // (`/Volumes` itself holds the project: kept too.)
            #expect(config(exclusions: rows).within(external) == ["/Volumes/Work/", "/Volumes//Work/src", "/Volumes/work/src", "/Volumes/WORK/other", "/Volumes/"])
            let network = HousekeepingRows.within(["/Network/Servers/nas/code/app", "/Network/other", "/Volumes/Work/src"], roots: ["/Network/Servers/nas/code"])
            #expect(network == ["/Network/Servers/nas/code/app", "/Network/other"])
            // A `/Volumes` name that is a link (the startup disk's) is followed by reading the link only.
            let volumes = base + "/Volumes"
            try FileManager.default.createDirectory(atPath: volumes + "/Data", withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: volumes + "/Startup", withDestinationPath: "/")
            try FileManager.default.createSymbolicLink(atPath: volumes + "/Here", withDestinationPath: "..")
            let spelled = [volumes + "/startup" + base + "/home/code/app", volumes + "/Here/home", volumes + "/Data/x", volumes + "/Startup/etc", volumes + "/Missing/x"]
            #expect(config(exclusions: spelled).within(scope, volumes: volumes) == [volumes + "/startup" + base + "/home/code/app", volumes + "/Here/home"])
            #expect(HousekeepingRows.aliasTarget("/nowhere/x", volumes: "/nowhere") == nil)
        }
    }

    /// A row that names no disk under `/Volumes` has no mount.
    @Test func aRowNamingNoDiskHasNoMount() {
        #expect(HousekeepingRows.mount(of: "/Volumes//x", volumes: "/Volumes") == nil)
        #expect(HousekeepingRows.mount(of: "/Volumes/Work/x", volumes: "/Volumes") == "/Volumes/Work")
    }

    /// A `/Volumes` link that cannot be read (its folder is listable but not searchable) leads nowhere.
    @Test func anUnreadableVolumesLinkLeadsNowhere() throws {
        try withScope { _, base in
            let volumes = base + "/Locked"
            try FileManager.default.createDirectory(atPath: volumes, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: volumes + "/Disk", withDestinationPath: "/")
            #expect(HousekeepingRows.aliasTarget(volumes + "/Disk", volumes: volumes) == "/")
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: volumes)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: volumes) }
            #expect(HousekeepingRows.aliasTarget(volumes + "/Disk", volumes: volumes) == nil)
        }
    }

    /// A build-folder row covers a checkout under it as written, or under where a link row
    /// leads; a row on a mounted disk only as written.
    @Test func aBuildFolderRowCoversACheckoutAsWrittenOrThroughALink() throws {
        try withScope { _, base in
            try FileManager.default.createSymbolicLink(atPath: base + "/link", withDestinationPath: base + "/home/code")
            let checkout = base + "/home/code/app"
            #expect(HousekeepingRows.covers([base + "/home/code/"], checkout))
            #expect(HousekeepingRows.covers([base + "/link"], checkout))
            #expect(!HousekeepingRows.covers([base + "/scratch", base + "/link-gone"], checkout))
            #expect(HousekeepingRows.covers(["/Volumes/NoSuchDisk/code"], "/Volumes/NoSuchDisk/code/app"))
            #expect(!HousekeepingRows.covers(["/Volumes/NoSuchDisk/code"], checkout))
        }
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

/// A config file with a housekeeping row the host cannot use.
@Suite struct DamagedHousekeepingTests {
    @Test func aBadRowScansButRemovesNothing() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        for path in [r.scratchpad, r.userBuild] { try r.folder(path) }
        r.age(r.project)
        let stored = try JSONDecoder().decode(HousekeepingConfig.self, from: Data(#"{"exclusions":["relative"]}"#.utf8))
        await r.start(housekeeping: stored)
        await r.tick(after: 601)
        // The scan still runs and reports; nothing goes, not even on the user's click.
        let report = try #require(await r.h.engine.lastReport())
        #expect(report.items.contains { $0.path == r.userBuild } && report.items.allSatisfy { $0.cleanupClass == "never" })
        _ = await r.h.engine.handleHousekeeping(.cleanUpLeftovers(ids: report.items.map(\.id)))
        #expect(r.exists(r.userBuild) && r.exists(r.scratchpad) && r.trash.withLock { $0 }.isEmpty)
        #expect(await r.h.engine.cleanups().isEmpty)
    }
}

/// A project's build folders go by themselves only where Octopod ran a session lately, or
/// where the user said so.
@Suite struct WorkedOnCheckoutTests {
    @Test func aProjectThatIsOnlyRunWaitsForTheClickUntilMarked() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        try r.folder(r.userBuild)
        r.age(r.project)
        await r.start(workedOn: false)
        await r.tick(after: 601)
        #expect(r.exists(r.userBuild) && r.trash.withLock { $0 }.isEmpty)
        let report = try #require(await r.h.engine.lastReport())
        let build = try #require(report.items.first { $0.path == r.userBuild })
        #expect(build.cleanupClass == "needsReview" && build.isSafe && !build.isAutomatic && build.note == CleanupClass.notWorkedOnNote)
        // Listed in Settings (by a folder above it, spelled with a doubled slash): it goes on the next run.
        var config = r.h.config
        config.housekeeping = HousekeepingConfig(buildFolderProjects: [(r.project as NSString).deletingLastPathComponent + "//"])
        await r.h.engine.reconfigure(config, notifier: nil)
        await r.tick(after: 6 * 3600)
        #expect(r.trash.withLock { $0 } == [r.userBuild])
    }

    @Test func aCheckoutASessionWorkedInIsNotedAndItsBuildFolderThenGoes() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        try r.folder(r.userBuild)
        r.age(r.project)
        await r.start(workedOn: false)
        try r.session("s-1", in: r.project, status: .idle)
        await r.tick(after: 1)
        let file = r.h.paths.root.path + "/housekeeping-checkouts.json"
        #expect(Set(SessionCheckouts(file: URL(fileURLWithPath: file)).load(now: r.h.clock.now).keys) == [DiskScope.canonical(r.project)])
        #expect(try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int == 0o600)
        // The session is removed; the next run takes the build folder.
        try r.h.store.removeSession(id: "s-1")
        await r.tick(after: 600)
        #expect(r.trash.withLock { $0 } == [r.userBuild])
    }

    @Test func aFileThatCannotBeWrittenLeavesThemWaiting() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        try r.folder(r.userBuild)
        r.age(r.project)
        await r.start(workedOn: false)
        // Something other than the user's file is in the way.
        let file = r.h.paths.root.path + "/housekeeping-checkouts.json"
        try FileManager.default.createSymbolicLink(atPath: file, withDestinationPath: r.h.base.path + "/elsewhere.json")
        try r.session("s-1", in: r.project, status: .idle)
        await r.tick(after: 1)
        #expect(r.logs.lines.contains { $0.hasPrefix("host: could not note where sessions work") })
        #expect(!r.exists(r.h.base.path + "/elsewhere.json"))
    }
}

@Suite struct SessionCheckoutsTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func onlyFullPathsSeenWithinTheWindowAreKeptTheNewestFirst() {
        let stored: [String: Date] = [
            "/a": now - 86_400, "/old": now - SessionCheckouts.window - 1, "/future": now + 60, "relative": now, "/x/../y": now,
        ]
        #expect(SessionCheckouts.kept(stored, now: now) == ["/a": now - 86_400])
        let many = Dictionary(uniqueKeysWithValues: (0..<600).map { ("/p/\($0)", now - Double($0)) })
        let kept = SessionCheckouts.kept(many, now: now)
        #expect(kept.count == SessionCheckouts.maxEntries && kept["/p/0"] != nil && kept["/p/599"] == nil)
    }

    @Test func aCheckoutIsWrittenAgainOnlyWhenNewOrAnHourOld() {
        let first = SessionCheckouts.seen(["/a", "relative"], in: [:], now: now)
        #expect(first.all == ["/a": now] && first.changed)
        #expect(!SessionCheckouts.seen(["/a"], in: first.all, now: now + 3_599).changed)
        #expect(SessionCheckouts.seen(["/a"], in: first.all, now: now + 3_600) == (["/a": now + 3_600], true))
        #expect(!SessionCheckouts.seen([], in: first.all, now: now).changed)
    }

    @Test func aFileThatIsNotOneOfOursReadsAsEmpty() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("hk-checkouts-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        let checkouts = SessionCheckouts(file: base.appendingPathComponent("c.json"))
        #expect(checkouts.load(now: now).isEmpty)
        try checkouts.save(["/a": now])
        #expect(checkouts.load(now: now) == ["/a": now])
        try Data("not json".utf8).write(to: checkouts.file)
        #expect(checkouts.load(now: now).isEmpty)
        try Data(count: SessionCheckouts.maxFileBytes + 1).write(to: checkouts.file)
        #expect(checkouts.load(now: now).isEmpty)
        try FileManager.default.removeItem(at: checkouts.file)
        try FileManager.default.createSymbolicLink(at: checkouts.file, withDestinationURL: base.appendingPathComponent("other.json"))
        try JSONEncoder().encode(["/a": now]).write(to: base.appendingPathComponent("other.json"))
        #expect(checkouts.load(now: now).isEmpty)
        #expect(throws: (any Error).self) { try checkouts.save(["/a": now]) }
    }
}

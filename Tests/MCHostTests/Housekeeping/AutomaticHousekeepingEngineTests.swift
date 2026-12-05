import Darwin
import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A git writer that refuses `git worktree remove` and runs everything else.
struct RefusingRemovals: ProcessRunning {
    let real = RealGitRunner()

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        if args.contains("remove") { return ProcessResult(status: 1, stdout: Data(), stderr: Data("fatal: no".utf8)) }
        return try await real.run(executable, args, stdin: stdin)
    }
}

/// An engine with housekeeping switched on over a real repository (`demo`), a fake clock, a
/// fake Trash (a folder), a calm probe and a roomy disk. Everything on disk is made a month
/// old by the fake clock, so the tests do not depend on the day they run.
final class HousekeepingRig: @unchecked Sendable {
    let h: EngineHarness
    let tool: GitFixture
    let trash = Mutex<[String]>([])
    let free = Mutex<Int64>(500_000_000_000)
    let probes = Mutex(0)
    let onTrash = Mutex<(@Sendable () -> Void)?>(nil)
    let logs = GitLog()
    var project: String { h.projectPath }
    var scratchpad: String { h.base.path + "/scratch/" + LeftoverScanner.escaped(h.projectPath) + "/s-old" }
    var userBuild: String { h.projectPath + "/.build" }
    var other: String { h.base.path + "/projects/other" }

    init(refusingGit: Bool = false) async throws {
        let logs = logs
        h = try EngineHarness(log: logs.append, git: { root in
            // Real git on the rig's repository, through the one seam that may start it.
            GitService(
                hostRoot: root, tools: RealGitRunner.tools, reader: RealGitRunner(),
                writer: refusingGit ? RefusingRemovals() : RealGitRunner())
        })
        tool = try GitFixture(withGh: false)
        try tool.run(["init", "-q", "-b", "main", h.projectPath])
        for (key, value) in [("user.name", "Test"), ("user.email", "t@example.com")] { try git(["config", key, value]) }
        try Data(".build\n".utf8).write(to: URL(fileURLWithPath: h.projectPath + "/.gitignore"))
        try git(["add", "."])
        try git(["commit", "-q", "-m", "First"])
        // A second project, for a session to work in without making `demo` live.
        try FileManager.default.createDirectory(atPath: other + "/.git", withIntermediateDirectories: true)
    }

    /// Points the engine at the rig's folders. Called after the fixture is on disk.
    /// `workedOn`: Octopod ran a session in `demo`'s own checkout yesterday, so its build
    /// folders may go by themselves.
    func start(on: Bool = true, housekeeping: HousekeepingConfig? = nil, workedOn: Bool = true) async {
        if workedOn {
            try? await h.engine.sessionCheckouts.save([DiskScope.canonical(project): h.clock.now.addingTimeInterval(-86_400)])
        }
        let trashed = h.base.appendingPathComponent("trashed")
        try? FileManager.default.createDirectory(at: trashed, withIntermediateDirectories: true)
        await h.engine.useHousekeeping(home: h.base.path, scratchRoot: h.base.path + "/scratch") { [self] url in
            let place = trashed.appendingPathComponent(UUID().uuidString)
            guard (try? FileManager.default.moveItem(at: url, to: place)) != nil else { return nil }
            trash.withLock { $0.append(url.path) }
            onTrash.withLock { $0 }?()
            return place
        }
        await h.engine.useHousekeeping(
            probe: LoadProbe(loadPerCore: { [self] in probes.withLock { $0 += 1 }; return 0.1 }, thermalIsCalm: { true }),
            volume: { [self] _ in (1_000_000_000_000, free.withLock { $0 }) })
        var config = h.config
        config.housekeeping = housekeeping ?? HousekeepingConfig(cleansAutomatically: on)
        await h.engine.reconfigure(config, notifier: nil)
    }

    @discardableResult
    func git(_ args: [String], in directory: String? = nil) throws -> String {
        try tool.run(["-C", directory ?? h.projectPath] + args)
    }

    /// A folder holding one file, a month old.
    func folder(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try Data(count: 8_192).write(to: URL(fileURLWithPath: path + "/blob"))
        age(path)
    }

    /// Makes `path`, everything in it and its parent a month old by the fake clock.
    func age(_ path: String) {
        let old = [FileAttributeKey.modificationDate: h.clock.now.addingTimeInterval(-30 * 86_400)]
        let inside = (FileManager.default.enumerator(atPath: path)?.allObjects as? [String] ?? []).map { path + "/" + $0 }
        for entry in inside.reversed() + [path, (path as NSString).deletingLastPathComponent] {
            try? FileManager.default.setAttributes(old, ofItemAtPath: entry)
        }
    }

    /// A worktree the app made for session `id`, in the registry, on a branch at main's HEAD.
    func appWorktree(_ id: String, ended: Bool = true) async throws -> String {
        let registry = await h.engine.git.registry
        let path = try registry.preparePath(repoPath: project, sessionId: id)
        try git(["worktree", "add", "-q", "-b", "mc/" + id, path])
        try registry.insert(WorktreeRecord(
            sessionId: id, repoPath: project, path: path, branch: "mc/" + id, base: try git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines),
            createdAt: h.clock.now, ended: false))
        if ended { try registry.markEnded(id) }
        age(path)
        return path
    }

    /// A session row, working in `other` unless told where.
    func session(_ id: String, in path: String? = nil, status: SessionStatus = .working) throws {
        try h.store.upsert(SessionInfo(
            id: id, name: id, projectPath: path ?? other, status: status, lastActivity: h.clock.now, task: nil, agent: .claude))
    }

    /// The clock moves on, the engine's tick runs, and the run it started (if any) ends.
    func tick(after seconds: TimeInterval) async {
        h.clock.advance(by: seconds)
        await h.engine.housekeepIfDue()
        await h.engine.housekeepingRunEnded()
    }

    var logFile: String { h.paths.root.path + "/cleanup-log.json" }

    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    func cleanup() {
        h.cleanup()
        tool.cleanup()
    }
}

extension StreamRecorder {
    var results: [HousekeepingResult] {
        messages.compactMap { if case .housekeepingResult(let result) = $0 { result } else { nil } }
    }

    var reports: [HousekeepingReport] {
        messages.compactMap { if case .housekeeping(let report) = $0 { report } else { nil } }
    }
}

/// Real git runs here (the rig is a real repository), so the suite opts in to real processes.
@Suite(.realProcesses) struct AutomaticHousekeepingEngineTests {
    @Test func aDueRunRemovesEachClassItsOwnWayAndLogsIt() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        let appWorktree = try await r.appWorktree("ended-a")
        // An app worktree that still holds work stays; the build folder in it is the app's.
        let kept = try await r.appWorktree("ended-b")
        try Data("draft".utf8).write(to: URL(fileURLWithPath: kept + "/notes.txt"))
        let appBuild = kept + "/.build"
        // A worktree whose session has not ended is never a candidate, clean and merged or not.
        let open = try await r.appWorktree("open-c", ended: false)
        let reviewOnlyWorktree = r.h.base.path + "/trees/review"
        try r.git(["worktree", "add", "-q", "-b", "review", reviewOnlyWorktree])
        for path in [r.scratchpad, r.userBuild, appBuild] { try r.folder(path) }
        for path in [kept, reviewOnlyWorktree, r.project] { r.age(path) }
        await r.start()
        let stream = await r.h.subscribe()
        defer { stream.cancel() }

        // Not due before the start delay.
        await r.tick(after: 300)
        #expect(stream.reports.isEmpty && r.exists(r.userBuild))
        await r.tick(after: 301)
        #expect(r.trash.withLock { $0 } == [r.userBuild, r.scratchpad])
        #expect(!r.exists(appBuild) && !r.exists(appWorktree) && !r.exists(r.userBuild) && !r.exists(r.scratchpad))
        #expect(try !r.git(["branch"]).contains("mc/ended-a"))
        // The registry forgets the worktree git removed, and only that one.
        #expect(await r.h.engine.git.registry.all.map(\.sessionId).sorted() == ["ended-b", "open-c"])
        let cleanups = await r.h.engine.cleanups()
        try #require(cleanups.count == 4)
        #expect(cleanups.map(\.outcome) == [.removedByGit, .deleted, .trashed, .trashed])
        #expect(cleanups.map(\.cleanupClass) == ["appWorktree", "appBuildFolder", "scratchpad", "buildFolder"])
        #expect(cleanups.map(\.path) == [appWorktree, appBuild, r.scratchpad, r.userBuild])
        #expect(cleanups.allSatisfy { $0.automatic && $0.at == r.h.clock.now && $0.bytes > 0 })
        // The worktree's record says what else went with it, and where its commits are.
        #expect(cleanups[0].note == "files git ignores in it are deleted with it; clean, merged into main, its session ended")
        #expect(cleanups[0].trashPath == nil && cleanups[1].trashPath == nil)
        let inTrash = try #require(cleanups[2].trashPath)
        #expect(inTrash.hasPrefix(r.h.base.path + "/trashed/") && r.exists(inTrash + "/blob"))
        // What needs the user's look, or is never to be touched, is left; the first is counted.
        #expect(r.exists(reviewOnlyWorktree) && r.exists(kept + "/notes.txt") && r.exists(open))
        let report = try #require(await r.h.engine.lastReport())
        let review = try #require(report.items.first { $0.path == reviewOnlyWorktree })
        #expect(review.cleanupClass == "needsReview" && review.bytes > 0 && report.needsReviewBytes == review.bytes)
        #expect(report.items.first { $0.path == open }?.note == "its session has not ended")
        #expect(report.recentCleanups == cleanups.map { $0.shown(home: r.h.base.path) } && report.lastCleanup?.cleaned.count == 4)
        // The host shows its own home as "~"; the log itself keeps only the whole path.
        #expect(report.recentCleanups[3].displayPath == "~" + r.userBuild.dropFirst(r.h.base.path.count))
        #expect(cleanups.allSatisfy { $0.displayPath == nil })
        // Where a worktree's commits are, and what a restore could take back, come as fields.
        #expect(cleanups.map(\.mergedInto) == ["main", nil, nil, nil])
        #expect(cleanups.map(\.restorable) == [false, false, true, true])
        // What went to the Trash keeps which folder it was: the move kept its device and inode.
        #expect(cleanups[2].trashIdentity == SafeRemover.identity(of: inTrash).map(HostEngine.trashIdentity))
        #expect(cleanups[2].trashIdentity != nil && cleanups[3].trashIdentity != nil)
        #expect(cleanups[0].trashIdentity == nil && cleanups[1].trashIdentity == nil)
        #expect(report.cleanupCount == 4)
        // One result is announced, after the fresh report.
        #expect(await eventually { stream.results.count == 1 })
        let result = try #require(stream.results.first)
        #expect(result.automatic && result.failed.isEmpty && result.cleaned == [r.userBuild, r.scratchpad, appBuild, appWorktree])
        #expect(result.freedBytes == cleanups.reduce(0) { $0 + $1.bytes })
        #expect(result.trashedBytes == cleanups[2].bytes + cleanups[3].bytes)
        #expect(result.mode == .scheduled)
        #expect(result.classCounts == ["appWorktree": 1, "appBuildFolder": 1, "scratchpad": 1, "buildFolder": 1])
        #expect(try FileManager.default.attributesOfItem(atPath: r.h.paths.root.path + "/cleanup-log.json")[.posixPermissions] as? Int == 0o600)
    }

    @Test func aSessionThatStartedMidRunSavesItsCheckout() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        let appWorktree = try await r.appWorktree("back-a")
        for path in [r.scratchpad, r.userBuild] { try r.folder(path) }
        r.age(r.project)
        await r.start()
        // The scan saw no session. While the first item goes, the worktree's session comes back.
        r.onTrash.withLock { hook in hook = { try? r.session("back-a", in: r.project, status: .idle) } }
        await r.tick(after: 601)
        #expect(r.trash.withLock { $0 } == [r.userBuild])
        #expect(r.exists(r.scratchpad + "/blob") && r.exists(appWorktree))
        let result = try #require(await r.h.engine.lastReport()?.lastCleanup)
        #expect(result.cleaned == [r.userBuild])
        #expect(result.failed == [r.scratchpad + ": a session runs in its project", appWorktree + ": a session is using it"])
        #expect(await r.h.engine.cleanups().map(\.path) == [r.userBuild])
        #expect(r.logs.lines.contains("host: housekeeping left \(appWorktree): a session is using it"))
    }

    @Test func nothingRunsWhileASessionWorksUntilTwelveHoursPass() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        try r.folder(r.userBuild)
        r.age(r.project)
        try r.session("busy")
        await r.start()
        await r.tick(after: 601)
        await r.tick(after: 11 * 3600)
        #expect(r.exists(r.userBuild) && r.trash.withLock { $0 }.isEmpty)
        #expect(await r.h.engine.lastReport() == nil)
        // Twelve hours after it was due it runs anyway (in the background).
        await r.tick(after: 3600)
        #expect(r.trash.withLock { $0 } == [r.userBuild])
    }

    @Test func lowDiskRunsWhileBusyAndReportsWhatWentToTheTrash() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        try r.folder(r.userBuild)
        r.age(r.project)
        try r.session("busy")
        await r.start()
        let stream = await r.h.subscribe()
        defer { stream.cancel() }
        // Under 5% of the volume: at once, before the start delay and with a turn running.
        r.free.withLock { $0 = 49_000_000_000 }
        await r.tick(after: 1)
        #expect(await eventually { stream.results.count == 1 })
        let result = try #require(stream.results.first)
        #expect(result.trashedBytes > 0 && result.trashedBytes == result.freedBytes && result.cleaned == [r.userBuild])
        #expect(result.mode == .lowDisk && result.classCounts == ["buildFolder": 1])
        #expect(stream.reports.last?.volumeFreeBytes == 49_000_000_000)
    }

    @Test func withTheSwitchOffItScansAndRemovesNothing() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        for path in [r.scratchpad, r.userBuild] { try r.folder(path) }
        r.age(r.project)
        await r.start(on: false)
        await r.tick(after: 601)
        let report = try #require(await r.h.engine.lastReport())
        #expect(Set(report.items.filter(\.isAutomatic).map(\.path)) == [r.scratchpad, r.userBuild])
        #expect(r.exists(r.userBuild) && r.exists(r.scratchpad) && r.trash.withLock { $0 }.isEmpty)
        #expect(await r.h.engine.cleanups().isEmpty && report.lastCleanup == nil)
    }

    @Test func aRunThatRemovedNothingSendsNoToast() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        try r.git(["worktree", "add", "-q", "-b", "review", r.h.base.path + "/trees/review"])
        await r.start()
        let stream = await r.h.subscribe()
        defer { stream.cancel() }
        await r.tick(after: 601)
        #expect(await eventually { stream.reports.count == 1 })
        #expect(stream.results.isEmpty && stream.reports.count == 1)
        #expect(await r.h.engine.cleanups().isEmpty)
        // (The log was only proved writable.)
        #expect(try Data(contentsOf: URL(fileURLWithPath: r.logFile)) == Data("[]".utf8))
        // And the clean-up the user was last shown is not replaced by an empty one.
        #expect(await r.h.engine.housekeeping.lastCleanup == nil)
    }

    @Test func aRegistryThatCannotBeWrittenIsSaidAndTheRemovalStillLogged() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        let appWorktree = try await r.appWorktree("ended-a")
        await r.start()
        // The registry's folder is no longer private: it refuses to save into it.
        let worktrees = r.h.paths.root.path + "/worktrees"
        chmod(worktrees, 0o755)
        defer { chmod(worktrees, 0o700) }
        await r.tick(after: 601)
        #expect(!r.exists(appWorktree))
        #expect(r.logs.lines.contains { $0.hasPrefix("host: could not forget the worktree of ended-a") })
        #expect(await r.h.engine.cleanups().map(\.outcome) == [.removedByGit])
    }

    @Test func aGitRefusalIsLoggedAsAFailureAndTheWorktreeStays() async throws {
        let r = try await HousekeepingRig(refusingGit: true)
        defer { r.cleanup() }
        let appWorktree = try await r.appWorktree("ended-a")
        await r.start()
        await r.tick(after: 601)
        #expect(r.exists(appWorktree))
        #expect(try r.git(["branch"]).contains("mc/ended-a"))
        #expect(await r.h.engine.housekeeping.lastCleanup == nil)
        #expect(r.logs.lines.contains("host: housekeeping left \(appWorktree): git refused to remove the worktree"))
        #expect(await r.h.engine.cleanups().isEmpty)
    }

    /// REV2: an app worktree's exports go to the project before git removes it; when they
    /// cannot, it stays.
    @Test func anAppWorktreesExportsGoToTheProjectFirst() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        let moved = try await r.appWorktree("ended-a")
        #expect(SessionExport.write("kept", name: "a.md", checkout: moved) == .success(".octopod/exports/a.md"))
        let stuck = try await r.appWorktree("ended-b")
        #expect(SessionExport.write("stuck", name: "b.md", checkout: stuck) == .success(".octopod/exports/b.md"))
        try FileManager.default.createDirectory(atPath: stuck + "/.octopod/exports/sub", withIntermediateDirectories: true)
        for path in [moved, stuck] { r.age(path) }
        await r.start()
        await r.tick(after: 601)
        #expect(!r.exists(moved))
        #expect(try String(contentsOfFile: r.project + "/.octopod/exports/a.md", encoding: .utf8) == "kept")
        #expect(r.exists(stuck + "/.octopod/exports/sub"))
        #expect(try String(contentsOfFile: r.project + "/.octopod/exports/b.md", encoding: .utf8) == "stuck")
        #expect(r.logs.lines.contains("host: housekeeping left \(stuck): its exports could not be moved to the project"))
        #expect(await r.h.engine.cleanups().map(\.path) == [moved])
    }

    @Test func theTickDoesNotSpinAndASessionEndingMakesARunDueInFiveMinutes() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        await r.start()
        // Many ticks in one minute measure the Studio once.
        for _ in 0..<5 { await r.tick(after: 5) }
        #expect(r.probes.withLock { $0 } == 1)
        await r.tick(after: 600)
        let first = try #require(await r.h.engine.lastReport()?.scannedAt)
        // The next regular run is six hours away, and a new session changes nothing.
        try r.session("s-2", status: .idle)
        await r.tick(after: 3600)
        #expect(await r.h.engine.lastReport()?.scannedAt == first)
        // It ends: the schedule is asked on that very tick, and a run is due five minutes later.
        let asked = r.probes.withLock { $0 }
        // (Another session starts on the same tick: the count is the same, a session still ended.)
        try r.h.store.removeSession(id: "s-2")
        try r.session("s-3", status: .idle)
        await r.tick(after: 1)
        #expect(r.probes.withLock { $0 } == asked + 1)
        await r.tick(after: 200)
        #expect(await r.h.engine.lastReport()?.scannedAt == first)
        await r.tick(after: 100)
        #expect(await r.h.engine.lastReport()?.scannedAt == r.h.clock.now)
    }

    @Test func whenTheSessionsCannotBeReadNothingIsRemoved() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        for path in [r.scratchpad, r.userBuild] { try r.folder(path) }
        r.age(r.project)
        await r.start()
        // The store breaks while the first item goes: who is live is no longer known.
        r.onTrash.withLock { hook in hook = { try? r.h.store.rawDatabase.execute("ALTER TABLE sessions RENAME TO gone") } }
        await r.tick(after: 601)
        #expect(r.trash.withLock { $0 } == [r.userBuild] && r.exists(r.scratchpad))
        #expect(r.logs.lines.contains("host: housekeeping left \(r.scratchpad): the sessions could not be read: nothing is removed"))
        // A scan that cannot know who is live calls nothing removable.
        let blind = try #require(await r.h.engine.lastReport())
        #expect(!blind.items.isEmpty && blind.items.allSatisfy { !$0.isSafe && $0.note == "the sessions could not be read: nothing is removed" })
        // And no run starts at all while it stays broken.
        try r.folder(r.userBuild)
        r.age(r.project)
        await r.tick(after: 7 * 3600)
        #expect(r.exists(r.userBuild))
    }

    static let cache = OwnedCaches.Kind(folder: "previews", olderThan: 86_400, label: "previews of a session that was removed")

    @Test func anAppCacheOfARemovedSessionIsDeletedForGoodAndNeverListed() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        let previews = r.h.paths.root.path + "/previews"
        try r.session("here", status: .idle)
        for name in ["gone", "here", "fresh", ".incoming"] { try r.folder(previews + "/" + name) }
        try FileManager.default.setAttributes([.modificationDate: r.h.clock.now], ofItemAtPath: previews + "/fresh/blob")
        await r.start()
        let stream = await r.h.subscribe()
        defer { stream.cancel() }
        // The table is empty as shipped: nothing under the app's data folder is a cache.
        await r.tick(after: 601)
        #expect(try FileManager.default.contentsOfDirectory(atPath: previews).count == 4 && stream.results.isEmpty)
        await r.h.engine.useHousekeeping(cacheKinds: [Self.cache])
        await r.tick(after: 6 * 3600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: previews).sorted() == [".incoming", "fresh", "here"])
        #expect(await eventually { stream.results.count == 1 })
        #expect(stream.results.first?.cleaned == [previews + "/gone"] && stream.results.first?.trashedBytes == 0)
        let cleanups = await r.h.engine.cleanups()
        #expect(cleanups.map(\.cleanupClass) == ["appCache"] && cleanups.first?.outcome == .deleted)
        #expect(cleanups.first?.note == "previews of a session that was removed")
        // The app's own caches are never listed for a client, and a click cannot name one.
        #expect(stream.reports.allSatisfy { report in !report.items.contains { $0.path.hasPrefix(previews) } })
        try r.folder(previews + "/gone")
        let replies = await r.h.engine.handle(.cleanUpLeftovers(ids: ["unknown:" + previews + "/gone"]))
        #expect(replies.first == .housekeepingResult(HousekeepingResult(
            at: r.h.clock.now, automatic: false, freedBytes: 0, cleaned: [], failed: [], mode: .click, classCounts: [:])))
        #expect(r.exists(previews + "/gone/blob"))
    }

    @Test func nothingIsRemovedWhileTheLogCannotBeWritten() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        for path in [r.scratchpad, r.userBuild] { try r.folder(path) }
        r.age(r.project)
        // Something that is not the log is where the log goes.
        try FileManager.default.createDirectory(atPath: r.logFile, withIntermediateDirectories: true)
        await r.start()
        let stream = await r.h.subscribe()
        defer { stream.cancel() }
        // An automatic run only scans.
        await r.tick(after: 601)
        #expect(r.exists(r.userBuild) && r.exists(r.scratchpad) && r.trash.withLock { $0 }.isEmpty)
        #expect(await eventually { stream.reports.count == 1 })
        #expect(stream.results.isEmpty)
        #expect(r.logs.lines.filter { $0 == "host: the cleanup log cannot be written: nothing is removed" }.count == 1)
        #expect(await r.h.engine.housekeeping.lastCleanup == nil)
        // A click is refused item by item, with the reason.
        let replies = await r.h.engine.handle(.cleanUpLeftovers(ids: ["buildFolder:" + r.userBuild]))
        guard case .housekeepingResult(let result)? = replies.first else {
            Issue.record("no result")
            return
        }
        #expect(result.cleaned.isEmpty && result.failed == [r.userBuild + ": the cleanup log cannot be written: nothing is removed"])
        #expect(r.exists(r.userBuild + "/blob"))
    }

    @Test func aRemovalThatCouldNotBeLoggedIsTheLastOfItsRun() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        for path in [r.scratchpad, r.userBuild] { try r.folder(path) }
        r.age(r.project)
        await r.start()
        // The log breaks while the first item goes.
        r.onTrash.withLock { hook in
            hook = {
                try? FileManager.default.removeItem(atPath: r.logFile)
                try? FileManager.default.createDirectory(atPath: r.logFile, withIntermediateDirectories: true)
            }
        }
        await r.tick(after: 601)
        #expect(r.trash.withLock { $0 } == [r.userBuild] && r.exists(r.scratchpad + "/blob"))
        let result = try #require(await r.h.engine.housekeeping.lastCleanup)
        #expect(result.cleaned == [r.userBuild])
        #expect(result.failed == [r.scratchpad + ": the cleanup log cannot be written: nothing is removed"])
        // The one removal the cleanup log does not hold is named in the host's log.
        let line = try #require(r.logs.lines.first { $0.hasPrefix("host: the cleanup log could not be written, housekeeping stops") })
        #expect(line.hasSuffix("Removed and not logged: buildFolder (trashed) \(HousekeepingWire.pathHash(r.userBuild)) \(r.userBuild)"))
        #expect(HousekeepingWire.pathHash(r.userBuild).count == 12 && HousekeepingWire.pathHash("/a") != HousekeepingWire.pathHash("/b"))
    }

    @Test func eachRemovalIsLoggedAsItCompletes() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        for path in [r.scratchpad, r.userBuild] { try r.folder(path) }
        r.age(r.project)
        await r.start()
        // When the second item reaches the Trash, the first is already in the log's file.
        let seen = Mutex<[Int]>([])
        r.onTrash.withLock { hook in
            hook = {
                let stored = (try? JSONDecoder().decode([CleanupRecord].self, from: Data(contentsOf: URL(fileURLWithPath: r.logFile)))) ?? []
                seen.withLock { $0.append(stored.count) }
            }
        }
        await r.tick(after: 601)
        #expect(seen.withLock { $0 } == [0, 1])
        #expect(await r.h.engine.cleanups().count == 2)
    }

    @Test func aBuildFolderInsideAWorktreeThatGoesIsNotRemovedOrCountedOnItsOwn() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        let appWorktree = try await r.appWorktree("ended-a")
        try r.folder(appWorktree + "/.build")
        r.age(appWorktree)
        await r.start()
        await r.tick(after: 601)
        // Git took the worktree whole; deleting the build folder first would have made it look fresh.
        #expect(!r.exists(appWorktree))
        let cleanups = await r.h.engine.cleanups()
        #expect(cleanups.map(\.path) == [appWorktree] && cleanups.first?.outcome == .removedByGit)
        let result = try #require(await r.h.engine.housekeeping.lastCleanup)
        #expect(result.failed.isEmpty && result.cleaned == [appWorktree] && result.freedBytes == cleanups.first?.bytes)
        // The order, and what is held by another chosen item, as a rule.
        func item(_ kind: HousekeepingItem.Kind, _ path: String, _ cleanupClass: String) -> Leftover {
            Leftover(item: HousekeepingItem(kind: kind, path: path, bytes: 1, isSafe: true, isAutomatic: true, note: "", cleanupClass: cleanupClass))
        }
        let chosen = [
            item(.worktree, "/w/a", "appWorktree"), item(.buildFolder, "/w/a/.build", "appBuildFolder"), item(.buildFolder, "/w/a/deep/er/.build", "buildFolder"),
            item(.buildFolder, "/w/ab/.build", "appBuildFolder"), item(.scratchpad, "/s/x", "scratchpad"), item(.buildFolder, "/p/.build", "buildFolder"),
        ]
        #expect(HostEngine.inOrder(chosen).map(\.item.path) == ["/p/.build", "/s/x", "/w/ab/.build", "/w/a"])
    }

    @Test func aRunDoesNotHoldUpTheTickAndItsScheduleIsNotReplaced() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        try r.folder(r.userBuild)
        r.age(r.project)
        await r.start()
        // The run stops in the Trash until the test lets it go on.
        let reached = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        r.onTrash.withLock { hook in
            hook = {
                reached.signal()
                proceed.wait()
            }
        }
        r.h.clock.advance(by: 601)
        await r.h.engine.housekeepIfDue()
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                reached.wait()
                continuation.resume()
            }
        }
        // The tick came back while the run is still going; more ticks start no second run.
        let running = try #require(await r.h.engine.housekeeping.schedule)
        r.free.withLock { $0 = 1 }
        r.h.clock.advance(by: 3_700)
        await r.h.engine.housekeepIfDue()
        await r.h.engine.configureHousekeeping(home: r.h.base.path)
        #expect(await r.h.engine.housekeeping.schedule == running)
        #expect(r.trash.withLock { $0 } == [r.userBuild])
        proceed.signal()
        await r.h.engine.housekeepingRunEnded()
        #expect(await r.h.engine.housekeeping.running == nil)
        #expect(await r.h.engine.housekeeping.schedule != running)
        #expect(await r.h.engine.cleanups().map(\.path) == [r.userBuild])
        // With no run in progress, configuring starts the schedule afresh.
        await r.h.engine.configureHousekeeping(home: r.h.base.path)
        #expect(await r.h.engine.housekeeping.schedule == HousekeepingSchedule(startedAt: r.h.clock.now))
    }

    @Test func unlessReplacedTheTrashIsTheUsersAndRefusesWhatIsNotThere() {
        // (Nothing is trashed by this test: the path does not exist.)
        let missing = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-missing-" + UUID().uuidString)
        #expect(HousekeepingState().trash(missing) == nil)
        #expect(HousekeepingState().cacheKinds.isEmpty)
    }

    @Test func theScheduleIsAskedWhenItSaidAndAtLeastOnceAMinute() {
        let now = Date(timeIntervalSince1970: 1_000)
        #expect(HostEngine.nextCheck(after: .wait(until: now.addingTimeInterval(10)), at: now) == now.addingTimeInterval(10))
        #expect(HostEngine.nextCheck(after: .wait(until: now.addingTimeInterval(3_600)), at: now) == now.addingTimeInterval(60))
        // A time that is not ahead never makes the tick ask again at once.
        #expect(HostEngine.nextCheck(after: .wait(until: now), at: now) == now.addingTimeInterval(60))
        #expect(HostEngine.nextCheck(after: .wait(until: now.addingTimeInterval(-5)), at: now) == now.addingTimeInterval(60))
        #expect(HostEngine.nextCheck(after: .run(.normal), at: now) == now.addingTimeInterval(60))
    }
}

@Suite struct LoadProbeTests {
    @Test func anUnknownLoadReadsAsBusy() throws {
        #expect(LoadProbe.perCore(load: 2.8, cores: 4) == 0.7)
        #expect(LoadProbe.perCore(load: nil, cores: 4) == .infinity)
        #expect(LoadProbe.perCore(load: 1, cores: 0) == .infinity)
        #expect(LoadProbe.loadAverage { _, _ in -1 } == nil)
        #expect(LoadProbe.loadAverage { loads, _ in loads?.pointee = 3.5; return 1 } == 3.5)
        #expect(try #require(LoadProbe.loadAverage()) >= 0)
        #expect(LoadProbe.system.loadPerCore() >= 0)
        #expect(LoadProbe.system.thermalIsCalm() == LoadProbe.isCalm(ProcessInfo.processInfo.thermalState))
    }

    @Test func onlyNominalAndFairAreCalm() {
        #expect(LoadProbe.isCalm(.nominal) && LoadProbe.isCalm(.fair))
        #expect(!LoadProbe.isCalm(.serious) && !LoadProbe.isCalm(.critical))
    }
}

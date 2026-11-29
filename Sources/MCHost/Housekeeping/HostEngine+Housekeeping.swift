import Foundation
import MCProtocol

/// Whether a scheduled run may clean the safest leftovers by itself. Off unless the user
/// turns it on in Settings.
public struct HousekeepingConfig: Codable, Sendable, Equatable {
    public var cleansAutomatically: Bool

    public init(cleansAutomatically: Bool = false) {
        self.cleansAutomatically = cleansAutomatically
    }
}

/// What the engine remembers of housekeeping, and where it looks (replaced in tests).
struct HousekeepingState: Sendable {
    var report: HousekeepingReport?
    var lastCleanup: HousekeepingResult?
    /// The user's home folder; empty until the app says where it is: nothing is scanned before.
    var home = ""
    var scratchRoot = "/private/tmp/claude-\(getuid())"
    /// When scheduled runs happen; nil until housekeeping is configured.
    var schedule: HousekeepingSchedule?
    /// The schedule is not asked again before this: the Studio is measured at most once per `checkEvery`.
    var nextCheckAt: Date?
    /// How many sessions the last tick saw.
    var sessionCount: Int?
    var probe = LoadProbe.system
    var volume: @Sendable (String) -> (total: Int64, free: Int64)? = DiskMeter.volume
    var trash: @Sendable (URL) -> URL? = LeftoverCleaner.moveToTrash
    /// The longest one scan measures sizes for.
    var scanTime: TimeInterval = 45
}

/// Housekeeping: the host looks for what AI work left on the Studio's disk (at quiet
/// moments and when asked; local, no model, no cost) and removes only what its own rules
/// call safe (`LeftoverScanner`, `CleanupClass`), each item classified again at the moment
/// it is removed (`LeftoverCleaner`): what a client's `cleanUpLeftovers` names (the user's
/// click) or, if the user turned that on, the automatic classes on a scheduled run. Every
/// removal is written to `CleanupLog`.
extension HostEngine {
    static let housekeepingUnavailable = "housekeeping is not available"
    /// The schedule is asked, and the Studio measured, at most this often.
    static let housekeepingCheckEvery = HousekeepingSchedule.shortestRecheck
    /// How many of the log's records a report carries (the newest).
    static let reportedCleanups = 50
    static let loggedPathBytes = 1_200

    /// Turns housekeeping on for the user's home folder and starts its schedule.
    public func configureHousekeeping(home: String) {
        housekeeping.home = home
        housekeeping.schedule = HousekeepingSchedule(startedAt: clock())
        housekeeping.nextCheckAt = nil
    }

    var cleanupLog: CleanupLog {
        CleanupLog(file: paths.root.appendingPathComponent("cleanup-log.json"), log: log)
    }

    func handleHousekeeping(_ message: ClientMessage) async -> [ServerMessage] {
        guard !housekeeping.home.isEmpty else { return [.error(Self.housekeepingUnavailable)] }
        guard case .cleanUpLeftovers(let ids) = message else {
            return [.housekeeping(await scanLeftovers().report)]
        }
        let result = await cleanUp(automatic: false) { ids.contains($0.id) }
        return [.housekeepingResult(result), .housekeeping(await scanLeftovers().report)]
    }

    var diskScope: DiskScope {
        DiskScope(
            home: housekeeping.home, projects: scanProjects().map(\.path), appSupport: paths.root.path,
            scratchRoot: housekeeping.scratchRoot)
    }

    /// A scanner over what the host knows right now: where every session works, which
    /// registry worktrees belong to a session that ended (and to none the host still has)
    /// and which do not.
    func leftoverScanner(sessions: [SessionInfo], scope: DiskScope) -> LeftoverScanner {
        let ids = Set(sessions.map(\.id))
        let records = git.registry.all
        let ended = records.filter { $0.ended && !ids.contains($0.sessionId) }.map(\.path)
        return LeftoverScanner(
            git: git.reader, scope: scope, liveDirectories: sessions.map(\.projectPath) + sessions.map { checkoutRoot(of: $0).path },
            now: clock(), deadline: Date().addingTimeInterval(housekeeping.scanTime), appWorktrees: Set(ended),
            openWorktrees: Set(records.map(\.path)).subtracting(ended), liveSessionIds: ids)
    }

    /// The scanner a removal classifies with; nil when the store cannot say which sessions
    /// there are: then nothing is removed.
    func currentScanner() -> LeftoverScanner? {
        guard let sessions = try? store.sessions() else { return nil }
        return leftoverScanner(sessions: sessions, scope: diskScope)
    }

    /// Scans now, remembers the report and tells every client. `withCaches` also looks for
    /// the app's own caches, which are in `found` and never in the report.
    @discardableResult
    func scanLeftovers(
        priority: TaskPriority = .utility, withCaches: Bool = false
    ) async -> (report: HousekeepingReport, found: [Leftover]) {
        let scope = diskScope
        let scanner = leftoverScanner(sessions: storedSessions(), scope: scope)
        let home = housekeeping.home
        let (found, totals, complete, caches) = await Task.detached(priority: priority) {
            let scanned = await scanner.scan(projects: scope.projects)
            let totals = [("Claude transcripts", home + "/.claude/projects"), ("Codex sessions", home + "/.codex/sessions"),
                          ("Octopod’s own data", scope.appSupport)].map { label, path in
                HousekeepingTotal(label: label, path: path, bytes: DiskMeter.size(of: path, until: scanner.deadline).bytes)
            }
            let caches = withCaches ? scanner.caches().map { $0.with(bytes: DiskMeter.size(of: $0.item.path, until: scanner.deadline).bytes) } : []
            return (scanned.found, totals, scanned.complete, caches)
        }.value
        let volume = housekeeping.volume(home)
        let review = found.filter { $0.cleanupClass == .needsReview }.reduce(Int64(0)) { $0 + $1.item.bytes }
        let report = HousekeepingReport(
            scannedAt: clock(), volumeTotalBytes: volume?.total, volumeFreeBytes: volume?.free,
            items: Array(found.map(\.item).prefix(HousekeepingReport.maxItems)), totals: totals, isComplete: complete,
            lastCleanup: housekeeping.lastCleanup, recentCleanups: Array(cleanups().prefix(Self.reportedCleanups)),
            needsReviewBytes: review)
        housekeeping.report = report
        broadcast(.housekeeping(report))
        return (report, found + caches)
    }

    /// Scans again and removes the leftovers `wanted` picks (and, on an automatic run, the
    /// app's own caches), each only if it is still in its class when its turn comes. What
    /// goes to the Trash goes first, then what is deleted, then worktrees, so that a build
    /// folder is not reported missing because its worktree went before it.
    func cleanUp(
        automatic: Bool, priority: TaskPriority = .utility, _ wanted: @Sendable (HousekeepingItem) -> Bool
    ) async -> HousekeepingResult {
        let cleaner = LeftoverCleaner(git: git.writer, trash: housekeeping.trash) { [weak self] in await self?.currentScanner() }
        let found = await scanLeftovers(priority: priority, withCaches: automatic).found
        let chosen = found.filter { wanted($0.item) || (automatic && $0.cleanupClass == .appCache) }
            .sorted { (Self.turn($0), $0.item.path) < (Self.turn($1), $1.item.path) }
        let verdicts = await Task.detached(priority: priority) {
            var verdicts: [LeftoverCleaner.Verdict] = []
            for leftover in chosen { verdicts.append(await cleaner.remove(leftover)) }
            return verdicts
        }.value
        return record(zip(chosen, verdicts), automatic: automatic)
    }

    private static func turn(_ leftover: Leftover) -> Int {
        [CleanupClass.Removal.trash, .permanent].firstIndex(of: LeftoverCleaner.method(leftover)) ?? 2
    }

    /// Writes what a clean-up did to the cleanup log and the host's log, and remembers it.
    private func record(_ done: Zip2Sequence<[Leftover], [LeftoverCleaner.Verdict]>, automatic: Bool) -> HousekeepingResult {
        var records: [CleanupRecord] = []
        var failed: [String] = []
        for (leftover, verdict) in done {
            let item = leftover.item
            switch verdict {
            case .left(let problem):
                failed.append(item.path + ": " + problem)
                // (A path is whatever an agent named a folder: one bounded line of it in the log.)
                log("host: housekeeping left " + SupervisorText.line(item.path + ": " + problem, maxBytes: Self.loggedPathBytes))
            case .removed(let outcome, let trashPath):
                records.append(CleanupRecord(
                    at: clock(), path: item.path, bytes: item.bytes, cleanupClass: leftover.cleanupClass.rawValue, outcome: outcome,
                    trashPath: trashPath, note: item.note, automatic: automatic))
            }
        }
        let bytes = { (kept: [CleanupRecord]) in kept.reduce(Int64(0)) { $0 + $1.bytes } }
        let result = HousekeepingResult(
            at: clock(), automatic: automatic, freedBytes: bytes(records), cleaned: records.map(\.path), failed: failed,
            trashedBytes: bytes(records.filter { $0.outcome == .trashed }))
        housekeeping.lastCleanup = result
        log("host: housekeeping removed \(records.count) leftovers (\(HousekeepingFormat.bytes(result.freedBytes))), left \(failed.count)")
        guard !records.isEmpty else { return result }
        if records.contains(where: { $0.outcome == .removedByGit }) { forgetRemovedWorktrees() }
        do {
            try cleanupLog.append(records, now: clock())
        } catch {
            log("host: the cleanup log could not be written: \(error)")
        }
        return result
    }

    /// After git removed worktrees: the registry forgets its ended records whose folder is
    /// gone, as `GitService` does when it removes one itself (the branch, if kept, stays).
    private func forgetRemovedWorktrees() {
        for record in git.registry.all where record.ended && DiskMeter.type(of: record.path) == 0 {
            do {
                try git.registry.remove(record.sessionId)
            } catch {
                log("host: could not forget the worktree of \(record.sessionId): \(error)")
            }
        }
    }

    /// Called on every tick. Asks the schedule (at most once per `housekeepingCheckEvery`)
    /// whether a run is due and the Studio quiet, and then runs: a scan, and with the
    /// user's switch on the removal of the automatic classes. Nothing happens while the
    /// store cannot say which sessions there are.
    func housekeepIfDue() async {
        let now = clock()
        guard var schedule = housekeeping.schedule, let sessions = try? store.sessions() else { return }
        let before = housekeeping.sessionCount ?? sessions.count
        housekeeping.sessionCount = sessions.count
        schedule.sessionsChanged(from: before, to: sessions.count, at: now)
        // A session ended: the schedule is asked on this tick, whatever the last answer was.
        let isDue = sessions.count < before || now >= housekeeping.nextCheckAt ?? now
        var decision = HousekeepingSchedule.Decision.wait(until: now)
        if isDue {
            let volume = housekeeping.volume(housekeeping.home)
            let conditions = HousekeepingSchedule.Conditions(
                anySessionWorking: sessions.contains { $0.status == .working }, loadPerCore: housekeeping.probe.loadPerCore(),
                thermalIsCalm: housekeeping.probe.thermalIsCalm(), freeBytes: volume?.free, totalBytes: volume?.total)
            decision = schedule.decide(
                at: now, conditions, lowDiskBytes: HousekeepingSchedule.lowDiskThreshold(totalBytes: volume?.total))
            housekeeping.nextCheckAt = now.addingTimeInterval(Self.housekeepingCheckEvery)
        }
        housekeeping.schedule = schedule
        guard case .run(let mode) = decision else { return }
        await runHousekeeping(priority: mode == .background ? .background : .utility)
        housekeeping.schedule?.finished(at: clock())
    }

    private func runHousekeeping(priority: TaskPriority) async {
        guard config.housekeeping?.cleansAutomatically == true else {
            await scanLeftovers(priority: priority)
            return
        }
        let result = await cleanUp(automatic: true, priority: priority) { $0.isAutomatic }
        guard !result.cleaned.isEmpty else { return }
        await scanLeftovers(priority: priority)
        broadcast(.housekeepingResult(result))
    }

    /// The log of removals, newest first.
    func cleanups() -> [CleanupRecord] {
        cleanupLog.all(now: clock())
    }

    func lastReport() -> HousekeepingReport? {
        housekeeping.report
    }

    // MARK: - What the supervisor's tools read

    public func supervisorLeftovers() async -> HousekeepingReport? {
        housekeeping.home.isEmpty ? nil : await scanLeftovers().report
    }

    /// Names and sizes under an allowed folder; nil for a path outside the scope.
    public func supervisorDiskUsage(path: String, depth: Int) async -> String? {
        let scope = diskScope
        let deadline = Date().addingTimeInterval(housekeeping.scanTime)
        guard !housekeeping.home.isEmpty, let directory = scope.resolve(path) else { return nil }
        let lines = await Task.detached { DiskListing.lines(of: directory, depth: depth, scope: scope, deadline: deadline) }.value
        return lines.isEmpty ? "(empty)" : lines.joined(separator: "\n")
    }

    // MARK: - Test hooks

    func useHousekeeping(home: String, scratchRoot: String, trash: @escaping @Sendable (URL) -> URL?) {
        configureHousekeeping(home: home)
        housekeeping.scratchRoot = scratchRoot
        housekeeping.trash = trash
    }

    func useHousekeeping(probe: LoadProbe, volume: @escaping @Sendable (String) -> (total: Int64, free: Int64)?) {
        housekeeping.probe = probe
        housekeeping.volume = volume
    }
}

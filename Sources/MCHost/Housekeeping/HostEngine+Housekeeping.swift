import Foundation
import MCProtocol

/// What the engine remembers of housekeeping, and where it looks (replaced in tests).
struct HousekeepingState: Sendable {
    var report: HousekeepingReport?
    var lastCleanup: HousekeepingResult?
    /// The user's home folder; empty until the app says where it is: nothing is scanned before.
    var home = ""
    var scratchRoot = "/private/tmp/claude-\(getuid())"
    /// When scheduled runs happen; nil until housekeeping is configured.
    var schedule: HousekeepingSchedule?
    /// The scan interval (`HousekeepingConfig.intervalHours`) the schedule runs on.
    var intervalHours: Int?
    /// The checkouts where Octopod ran a session lately (`SessionCheckouts`); nil until read.
    var workedOn: [String: Date]?
    /// The schedule is not asked again before this (`HostEngine.nextCheck`).
    var nextCheckAt: Date?
    /// The sessions the last tick saw.
    var sessionIds: Set<String>?
    /// The scheduled run in progress; nil when none is.
    var running: Task<Void, Never>?
    var probe = LoadProbe.system
    var volume: @Sendable (String) -> (total: Int64, free: Int64)? = DiskMeter.volume
    var trash: @Sendable (URL) -> URL? = LeftoverCleaner.moveToTrash
    var cacheKinds = OwnedCaches.table
    /// The longest one scan measures sizes for.
    var scanTime: TimeInterval = 45
    /// The log's records a restore or a deletion is changing now (`HostEngine+CleanupRestore`).
    var busyCleanups: Set<UUID> = []
    /// The names in the Trash those changes work on: two records that name one never run together.
    var busyTrashNames: Set<String> = []
    /// Runs after a restore or deletion moved something and before its record is written (tests).
    var afterCleanupChange: @Sendable () -> Void = {}
}

/// Housekeeping: the host looks for what AI work left on the Studio's disk (at quiet
/// moments and when asked; local, no model, no cost) and removes only what its own rules
/// call safe (`LeftoverScanner`, `CleanupClass`), each item classified again at the moment
/// it is removed (`LeftoverCleaner`): what a client's `cleanUpLeftovers` names (the user's
/// click) or, unless the user turned that off, the automatic classes on a scheduled run
/// (`HostConfig.effectiveHousekeeping`, which also gives the interval, the low-disk
/// threshold, the ages and the folders never to touch). Nothing
/// is removed unless `CleanupLog` can be written, and each removal is written to it as it
/// completes.
extension HostEngine {
    static let housekeepingUnavailable = "housekeeping is not available"
    static let logUnwritable = "the cleanup log cannot be written: nothing is removed"
    /// The Studio is measured at least this often (so that low disk is seen), and never
    /// more often.
    static let housekeepingCheckEvery = HousekeepingSchedule.shortestRecheck
    /// How many of the log's records a report carries (the newest).
    static let reportedCleanups = 50
    static let loggedPathBytes = 1_200

    /// Turns housekeeping on for the user's home folder and starts its schedule. While a
    /// scheduled run is in progress the schedule that started it stays.
    public func configureHousekeeping(home: String) {
        housekeeping.home = home
        guard housekeeping.running == nil else { return }
        let hours = config.effectiveHousekeeping.intervalHours
        housekeeping.schedule = HousekeepingSchedule(startedAt: clock(), settings: .init(interval: Self.seconds(hours: hours)))
        housekeeping.intervalHours = hours
        housekeeping.nextCheckAt = nil
    }

    /// A scan interval saved in Settings reaches the schedule on the next tick: the next
    /// regular run is one new interval from then, unless one was due sooner
    /// (`HousekeepingSchedule.changeInterval`).
    private func followIntervalSetting(at now: Date) {
        let hours = config.effectiveHousekeeping.intervalHours
        guard housekeeping.schedule != nil, hours != housekeeping.intervalHours else { return }
        housekeeping.schedule?.changeInterval(to: Self.seconds(hours: hours), at: now)
        housekeeping.intervalHours = hours
        housekeeping.nextCheckAt = nil
    }

    var sessionCheckouts: SessionCheckouts {
        SessionCheckouts(file: paths.root.appendingPathComponent("housekeeping-checkouts.json"))
    }

    /// Notes the checkouts the sessions work in, by their real paths, so that a project's
    /// build folders can go by themselves later (`SessionCheckouts`). A file that cannot be
    /// written is said in the host's log and leaves them waiting for the click.
    private func noteCheckouts(of sessions: [SessionInfo], at now: Date) {
        let known = housekeeping.workedOn ?? sessionCheckouts.load(now: now)
        let (all, changed) = SessionCheckouts.seen(sessions.map { DiskScope.canonical(checkoutRoot(of: $0).path) }, in: known, now: now)
        housekeeping.workedOn = all
        guard changed else { return }
        do {
            try sessionCheckouts.save(all)
        } catch {
            log("host: could not note where sessions work: \(error)")
        }
    }

    private static func seconds(hours: Int) -> TimeInterval {
        TimeInterval(hours) * 3600
    }

    var cleanupLog: CleanupLog {
        CleanupLog(file: paths.root.appendingPathComponent("cleanup-log.json"), log: log)
    }

    func handleHousekeeping(_ message: ClientMessage) async -> [ServerMessage] {
        guard !housekeeping.home.isEmpty else { return [.error(Self.housekeepingUnavailable)] }
        switch message {
        case .cleanUpLeftovers(let ids):
            let result = await cleanUp(mode: .click) { ids.contains($0.id) }
            return [.housekeepingResult(result), .housekeeping(await scanLeftovers().report)]
        case .restoreCleanup(let id):
            return await restoreCleanup(id)
        case .purgeCleanup(let id, _):
            return await purgeCleanup(id)
        default:
            return [.housekeeping(await scanLeftovers().report)]
        }
    }

    var diskScope: DiskScope {
        DiskScope(
            home: housekeeping.home, projects: scanProjects().map(\.path), appSupport: paths.root.path,
            scratchRoot: housekeeping.scratchRoot)
    }

    /// A scanner over what the host knows right now: where every session works, which
    /// registry worktrees belong to a session that ended (and to none the host still has)
    /// and which do not, and when the store's file was made (older broker journals are
    /// kept). When the store cannot say which sessions there are, the scanner is told so,
    /// and it calls nothing removable.
    func currentScanner() -> LeftoverScanner {
        let stored = try? store.sessions()
        let sessions = stored ?? []
        // With the sessions only a broker scan knows of: their journals are never leftovers.
        let ids = Set(sessions.map(\.id)).union(drive.brokerOnly)
        let records = git.registry.all
        let ended = records.filter { $0.ended && !ids.contains($0.sessionId) }.map(\.path)
        let settings = config.effectiveHousekeeping
        let scope = diskScope
        var scanner = LeftoverScanner(
            git: git.reader, scope: scope, liveDirectories: sessions.map(\.projectPath) + sessions.map { checkoutRoot(of: $0).path },
            now: clock(), deadline: Date().addingTimeInterval(housekeeping.scanTime), appWorktrees: Set(ended),
            excluded: settings.within(scope), openWorktrees: Set(records.map(\.path)).subtracting(ended), liveSessionIds: ids,
            sessionsKnown: stored != nil, cacheKinds: housekeeping.cacheKinds, buildFolderDays: settings.buildFolderDays,
            scratchpadDays: settings.scratchpadDays,
            workedOn: Set(SessionCheckouts.kept(housekeeping.workedOn ?? sessionCheckouts.load(now: clock()), now: clock()).keys),
            buildFolderProjects: settings.buildFolderProjects)
        scanner.storeCreatedAt = OwnedCaches.birthTime(of: paths.database.path)
        scanner.restoredPaths = Set(cleanups().filter { $0.outcome == .restored }.map(\.path))
        scanner.setAside = (try? store.setAsideSessions()) ?? []
        return scanner
    }

    /// Scans now, remembers the report and tells every client. `withCaches` also looks for
    /// the app's own caches, which are in `found` and never in the report.
    @discardableResult
    func scanLeftovers(
        priority: TaskPriority = .utility, withCaches: Bool = false
    ) async -> (report: HousekeepingReport, found: [Leftover]) {
        let scanner = currentScanner()
        let scope = scanner.scope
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
        let logged = cleanups()
        let review = found.filter { $0.cleanupClass == .needsReview }.reduce(Int64(0)) { $0 + $1.item.bytes }
        let report = HousekeepingWire.fitted(HousekeepingReport(
            scannedAt: clock(), volumeTotalBytes: volume?.total, volumeFreeBytes: volume?.free,
            items: found.prefix(HousekeepingReport.maxItems).map { HousekeepingWire.item($0.item) }, totals: totals, isComplete: complete,
            lastCleanup: housekeeping.lastCleanup, recentCleanups: logged.prefix(Self.reportedCleanups).map { $0.shown(home: home) },
            needsReviewBytes: review, cleanupCount: logged.count))
        housekeeping.report = report
        broadcast(.housekeeping(report))
        return (report, found + caches)
    }

    /// Scans again and removes the leftovers `wanted` picks (on an automatic run, any `mode`
    /// but `.click`, the app's own caches and ended brokers' journals are among them), each
    /// only if it is still in its class when its turn comes, and only while the cleanup log
    /// can be written.
    func cleanUp(
        mode: HousekeepingResult.Mode, priority: TaskPriority = .utility, _ wanted: @Sendable (HousekeepingItem) -> Bool
    ) async -> HousekeepingResult {
        let automatic = mode != .click
        let cleaner = LeftoverCleaner(git: git.writer, trash: housekeeping.trash) { [weak self] in await self?.currentScanner() }
        let found = await scanLeftovers(priority: priority, withCaches: automatic).found
        let chosen = Self.inOrder(found.filter { wanted($0.item) })
        // (Which record names each worktree, while the folders are still there to resolve.)
        let sessions = git.registry.all.reduce(into: [String: String]()) { $0[DiskScope.canonical($1.path)] = $1.sessionId }
        guard (try? cleanupLog.append([], now: clock())) != nil else {
            log("host: " + Self.logUnwritable)
            return summary(chosen.map { ($0, .left(Self.logUnwritable)) }, mode: mode)
        }
        let done = await Task.detached(priority: priority) {
            var done: [(Leftover, LeftoverCleaner.Verdict)] = []
            var isLogged = true
            for leftover in chosen {
                // A removal that could not be logged is the last one of the run.
                let verdict = isLogged ? await cleaner.remove(leftover) : .left(Self.logUnwritable)
                done.append((leftover, verdict))
                if isLogged { isLogged = await self.logged(leftover, verdict, automatic: automatic, session: sessions[leftover.item.path]) }
            }
            return done
        }.value
        return summary(done, mode: mode)
    }

    /// The order things go in, without what another chosen item holds: git takes a worktree
    /// whole, and deleting a build folder inside it first would only make the worktree
    /// look freshly changed. What goes to the Trash goes first, then what is deleted, then
    /// worktrees.
    static func inOrder(_ chosen: [Leftover]) -> [Leftover] {
        let paths = Set(chosen.map(\.item.path))
        func isHeld(_ path: String) -> Bool {
            let parent = (path as NSString).deletingLastPathComponent
            return parent != path && (paths.contains(parent) || isHeld(parent))
        }
        return chosen.filter { !isHeld($0.item.path) }.sorted { (turn($0), $0.item.path) < (turn($1), $1.item.path) }
    }

    private static func turn(_ leftover: Leftover) -> Int {
        [CleanupClass.Removal.trash, .permanent].firstIndex(of: LeftoverCleaner.method(leftover)) ?? 2
    }

    /// Writes one removal to the cleanup log as it completes, and tells the registry about
    /// a worktree git removed. False when the log could not be written.
    private func logged(_ leftover: Leftover, _ verdict: LeftoverCleaner.Verdict, automatic: Bool, session: String?) -> Bool {
        let item = leftover.item
        guard case .removed(let outcome, let trashPath) = verdict else { return true }
        if outcome == .removedByGit, let session { forgetWorktree(of: session) }
        do {
            try cleanupLog.append([CleanupRecord(
                at: clock(), path: item.path, bytes: item.bytes, cleanupClass: leftover.cleanupClass.rawValue, outcome: outcome,
                trashPath: trashPath, note: item.note, automatic: automatic,
                restorable: outcome == .trashed && trashPath != nil && leftover.identity != nil,
                mergedInto: outcome == .removedByGit ? leftover.mergedInto : nil,
                trashIdentity: outcome == .trashed ? leftover.identity.map(Self.trashIdentity) : nil)], now: clock())
            return true
        } catch {
            // The one removal the cleanup log does not hold is named here instead: its class, a
            // short hash of its path, and the path (the host's log keeps paths readable).
            log("host: the cleanup log could not be written, housekeeping stops: \(error). Removed and not logged: "
                + "\(leftover.cleanupClass.rawValue) (\(outcome.rawValue)) \(HousekeepingWire.pathHash(item.path)) "
                + SupervisorText.line(item.path, maxBytes: Self.loggedPathBytes))
            return false
        }
    }

    /// The registry forgets the worktree git just removed, as `GitService` does when it
    /// removes one itself (the branch, if kept, stays).
    private func forgetWorktree(of sessionId: String) {
        do {
            try git.registry.remove(sessionId)
        } catch {
            log("host: could not forget the worktree of \(sessionId): \(error)")
        }
    }

    /// What a clean-up did, for the clients and the host's log. An automatic run that
    /// removed nothing does not replace the last clean-up the user is shown.
    private func summary(_ done: [(Leftover, LeftoverCleaner.Verdict)], mode: HousekeepingResult.Mode) -> HousekeepingResult {
        var cleaned: [(path: String, bytes: Int64, trashed: Bool)] = []
        var classes: [String] = []
        var failed: [(path: String, problem: String)] = []
        for (leftover, verdict) in done {
            switch verdict {
            case .left(let problem):
                failed.append((leftover.item.path, problem))
                // (A path is whatever an agent named a folder: one bounded line of it in the log.)
                log("host: housekeeping left " + SupervisorText.line(leftover.item.path + ": " + problem, maxBytes: Self.loggedPathBytes))
            case .removed(let outcome, _):
                cleaned.append((leftover.item.path, leftover.item.bytes, outcome == .trashed))
                classes.append(leftover.cleanupClass.rawValue)
            }
        }
        let result = HousekeepingWire.result(at: clock(), mode: mode, cleaned: cleaned, failed: failed, classes: classes)
        if mode == .click || !cleaned.isEmpty { housekeeping.lastCleanup = result }
        log("host: housekeeping removed \(cleaned.count) leftovers (\(HousekeepingFormat.bytes(result.freedBytes))), left \(failed.count)")
        return result
    }

    /// Called on every tick; it never waits for a run (it is `async` only for its caller). It tells the schedule which sessions
    /// ended, asks it whether a run is due and the Studio quiet (`nextCheck` says how
    /// often), and starts the run as a task of its own. Nothing happens while the store
    /// cannot say which sessions there are.
    func housekeepIfDue() async {
        // Never beside the start-up's own collection of broker journals; the schedule is not
        // asked meanwhile, so the next tick decides as if this one had not come.
        guard !drive.reattaching else { return }
        let now = clock()
        followIntervalSetting(at: now)
        guard var schedule = housekeeping.schedule, let sessions = try? store.sessions() else { return }
        noteCheckouts(of: sessions, at: now)
        let ids = Set(sessions.map(\.id))
        let before = housekeeping.sessionIds ?? ids
        // By id: one session ending while another starts is still a session that ended.
        let ended = before.subtracting(ids).count
        housekeeping.sessionIds = ids
        schedule.sessionsChanged(from: before.count, to: before.count - ended, at: now)
        var decision = HousekeepingSchedule.Decision.wait(until: now)
        // A session ended: the schedule is asked on this tick, whatever the last answer was.
        if ended > 0 || now >= housekeeping.nextCheckAt ?? now {
            let volume = housekeeping.volume(housekeeping.home)
            let conditions = HousekeepingSchedule.Conditions(
                anySessionWorking: sessions.contains { $0.status == .working }, loadPerCore: housekeeping.probe.loadPerCore(),
                thermalIsCalm: housekeeping.probe.thermalIsCalm(), freeBytes: volume?.free, totalBytes: volume?.total)
            decision = schedule.decide(
                at: now, conditions, lowDiskBytes: config.effectiveHousekeeping.lowDiskBytes(totalBytes: volume?.total))
            housekeeping.nextCheckAt = Self.nextCheck(after: decision, at: now)
        }
        housekeeping.schedule = schedule
        guard case .run(let mode) = decision else { return }
        let priority: TaskPriority = mode == .background ? .background : .utility
        let run: HousekeepingResult.Mode = mode == .lowDisk ? .lowDisk : .scheduled
        housekeeping.running = Task(priority: priority) { [weak self] in await self?.runHousekeeping(mode: run, priority: priority) }
    }

    /// When the schedule is asked next: when it said to wait until, but within
    /// `housekeepingCheckEvery` (free space is only seen by asking), and never on the very
    /// next tick: a time that is not ahead reads as a minute from now.
    static func nextCheck(after decision: HousekeepingSchedule.Decision, at now: Date) -> Date {
        let soon = now.addingTimeInterval(housekeepingCheckEvery)
        guard case .wait(let until) = decision, until > now else { return soon }
        return min(until, soon)
    }

    /// One scheduled run: a scan, and with the user's switch on (as it is by default) the
    /// removal of the automatic classes. A run that removed something scans again and tells
    /// every client.
    private func runHousekeeping(mode: HousekeepingResult.Mode, priority: TaskPriority) async {
        if config.effectiveHousekeeping.cleansAutomatically {
            let result = await cleanUp(mode: mode, priority: priority) { $0.isAutomatic }
            if result.cleanedCount > 0 {
                await scanLeftovers(priority: priority)
                broadcast(.housekeepingResult(result))
            }
        } else {
            await scanLeftovers(priority: priority)
        }
        housekeeping.schedule?.finished(at: clock())
        housekeeping.running = nil
    }

    /// Waits for the scheduled run in progress, if there is one.
    func housekeepingRunEnded() async {
        await housekeeping.running?.value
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

    func useHousekeeping(cacheKinds: [OwnedCaches.Kind]) {
        housekeeping.cacheKinds = cacheKinds
    }
}

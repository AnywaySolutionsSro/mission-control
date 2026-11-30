import Foundation
import MCProtocol

/// Runs the initiative checks (spec §17.1) one at a time and keeps the suggestions feed.
///
/// Each call runs at most one due check, the longest-waiting first. While the Studio is not
/// quiet (spec §16.1) only the disk pressure check runs, plus a check that has waited
/// `longestWait` past its due time or the launch, whichever is later, as housekeeping does;
/// such a forced check waits while other heavy work (a housekeeping scan) runs, and runs at
/// background priority. A failed check leaves the feed as it was and logs one line, written
/// by the host; the schedule then holds it off for at least `CheckSchedule.failureRetry`. A
/// tool that is not installed clears its kinds, except for checks in `keepsWithoutResult`.
struct InitiativeRunner: Sendable {
    /// A check this long past due runs even when the Studio is busy (spec §16.1).
    static let longestWait: TimeInterval = 12 * 3600
    /// The checks that run whatever the Studio is doing.
    /// The agents' check only reads memory.
    static let busyChecks: Set<String> = [DiskPressureInitiative.checkId, AgentCliInitiative.checkId]
    /// The checks whose `notInstalled` means "nothing to read yet": their items stay.
    static let keepsWithoutResult: Set<String> = [CleanupReviewInitiative.checkId]

    let checks: [any InitiativeCheck]
    let runner: any ProcessRunning
    let tools: ToolLocator
    let store: SuggestionStore
    let log: @Sendable (String) -> Void

    init(
        checks: [any InitiativeCheck], runner: any ProcessRunning, tools: ToolLocator, store: SuggestionStore,
        log: @escaping @Sendable (String) -> Void
    ) {
        self.checks = checks
        self.runner = runner
        self.tools = tools
        self.store = store
        self.log = log
    }

    /// The schedule of these checks; for a repeated id, the first check's interval. Runs
    /// recorded before a restart whose date is not finite are dropped, and so are those of a
    /// check that `runsAtStart`: it is due at the launch.
    func schedule(startedAt: Date, lastRuns: [String: CheckSchedule.Run] = [:]) -> CheckSchedule {
        let intervals = Dictionary(checks.map { ($0.id, $0.interval) }, uniquingKeysWith: { first, _ in first })
        let atStart = Set(checks.filter(\.runsAtStart).map(\.id))
        return CheckSchedule(
            intervals: intervals, startedAt: startedAt,
            lastRuns: lastRuns.filter { $0.value.at.timeIntervalSince1970.isFinite && !atStart.contains($0.key) })
    }

    /// Runs the one check due next, if any, and records it in `schedule`. True when the feed
    /// changed. A clock that is not finite runs nothing. `heavyWork` is true while another
    /// heavy job (a housekeeping scan) runs: no check is forced then. A check that is
    /// `notReady` is not recorded and the next due one runs in its place.
    func runDue(_ schedule: inout CheckSchedule, now: Date, isQuiet: Bool, heavyWork: Bool = false) async -> Bool {
        guard now.timeIntervalSince1970.isFinite else { return false }
        var tried = Set<String>()
        while let (check, forced) = next(in: schedule, now: now, isQuiet: isQuiet, heavyWork: heavyWork, excluding: tried) {
            let result = forced ? await Self.inBackground(check, runner: runner, tools: tools) : await check.run(runner, tools: tools)
            if result == .notReady {
                tried.insert(check.id)
                continue
            }
            if case .failed = result {
                schedule.ran(check.id, at: now, failed: true)
            } else {
                schedule.ran(check.id, at: now, failed: false)
            }
            return apply(result, of: check, now: now)
        }
        return false
    }

    /// The check to run now: the longest-waiting due one the Studio's state allows, and
    /// whether it is forced on a busy Studio. The wait for the override counts from the
    /// launch at the earliest, so a long downtime does not make every check overdue at once.
    private func next(
        in schedule: CheckSchedule, now: Date, isQuiet: Bool, heavyWork: Bool, excluding tried: Set<String>
    ) -> (check: any InitiativeCheck, forced: Bool)? {
        let cutoff = now.addingTimeInterval(-Self.longestWait)
        let overdue = heavyWork || schedule.startedAt > cutoff ? [] : Set(schedule.due(at: cutoff))
        guard let id = schedule.due(at: now).first(where: {
            !tried.contains($0) && (isQuiet || Self.busyChecks.contains($0) || overdue.contains($0))
        }),
              let check = checks.first(where: { $0.id == id })
        else { return nil }
        return (check, !isQuiet && !Self.busyChecks.contains(id))
    }

    /// Runs `check` in a background-priority task, with its processes at background priority.
    /// The result comes back through a continuation: awaiting the task itself would raise its
    /// priority to the caller's.
    private static func inBackground(_ check: any InitiativeCheck, runner: any ProcessRunning, tools: ToolLocator) async -> CheckResult {
        await withCheckedContinuation { continuation in
            Task(priority: .background) {
                continuation.resume(returning: await CheckPriority.$isBackground.withValue(true) {
                    await check.run(runner, tools: tools)
                })
            }
        }
    }

    /// Stores what a run found. The feed before and after are compared, all projects together.
    private func apply(_ result: CheckResult, of check: any InitiativeCheck, now: Date) -> Bool {
        let facts: [SuggestionFact]
        switch result {
        case .failed(let reason):
            log("initiative: \(check.id) failed: \(reason)")
            return false
        case .notInstalled where Self.keepsWithoutResult.contains(check.id), .notReady:
            // `runDue` never passes `notReady`; a check that keeps its items without a result keeps them.
            return false
        case .notInstalled:
            facts = []
        case .facts(let found, let skipped):
            if skipped > 0 { log("initiative: \(check.id) dropped \(skipped) entries that failed validation") }
            facts = found
        }
        let before = try? store.visible(now: now, projectPath: nil)
        do {
            for kind in check.kinds {
                try store.replace(kind: kind, with: facts.filter { $0.kind == kind }, now: now)
            }
        } catch {
            log("initiative: could not store what \(check.id) found: \(error)")
            return false
        }
        let after = try? store.visible(now: now, projectPath: nil)
        return before?.items != after?.items || before?.more != after?.more
    }
}

/// The macOS update check (`MacOSUpdateCheck`) as the loop runs it: its fixed executable and
/// arguments, on its own runner (`softwareupdate` may take 180 s), with 1 MiB of output.
struct MacOSUpdateInitiative: InitiativeCheck {
    var id: String { "macOS" }
    var kinds: [Suggestion.Kind] { [.macOSUpdate] }
    var interval: TimeInterval { MacOSUpdateCheck.interval }
    /// Built with `MacOSUpdateCheck.timeout`; the shared runner passed to `run` is not used.
    let runner: any ProcessRunning

    func run(_ shared: any ProcessRunning, tools: ToolLocator) async -> CheckResult {
        let label = "softwareupdate"
        guard tools.isExecutable(MacOSUpdateCheck.executable) else { return .notInstalled }
        let output: ProcessResult
        do {
            output = try await runner.run(
                URL(fileURLWithPath: MacOSUpdateCheck.executable), MacOSUpdateCheck.arguments, stdin: nil)
        } catch ProcessRunnerError.timedOut {
            return .failed("\(label) timed out")
        } catch ProcessRunnerError.outputTooLarge {
            return PackageCheckRun.tooLarge(label)
        } catch {
            return .failed("\(label) could not run")
        }
        guard output.status == 0 else { return .failed("\(label) exited with status \(output.status)") }
        guard output.stdout.count <= CheckLimits.outputLimit else { return PackageCheckRun.tooLarge(label) }
        let parsed = MacOSUpdateCheck.parseCounting(String(decoding: output.stdout, as: UTF8.self))
        return .facts(parsed.facts, skipped: parsed.dropped)
    }
}

/// The disk pressure check (`DiskPressureCheck`) against housekeeping's low-disk threshold.
/// Free space the system does not give fails the run, so the last item stays.
struct DiskPressureInitiative: InitiativeCheck {
    static let checkId = "disk"
    var id: String { Self.checkId }
    var kinds: [Suggestion.Kind] { [.diskPressure] }
    var interval: TimeInterval { DiskPressureCheck.interval }
    let volume: @Sendable () async -> (total: Int64, free: Int64)?

    func run(_ runner: any ProcessRunning, tools: ToolLocator) async -> CheckResult {
        guard let volume = await volume() else { return .failed("the free space of the Studio could not be read") }
        let threshold = HousekeepingSchedule.lowDiskThreshold(totalBytes: volume.total)
        let fact = DiskPressureCheck.fact(free: volume.free, total: volume.total, threshold: threshold)
        return .facts(fact.map { [$0] } ?? [], skipped: 0)
    }
}

/// The clean-up to review check (`CleanupReviewCheck`) over housekeeping's last scan. With no
/// scan yet it is `notInstalled`, and the runner keeps the item it had (`keepsWithoutResult`).
struct CleanupReviewInitiative: InitiativeCheck {
    static let checkId = "cleanup"
    /// How often the last scan is read: a scan runs every few hours.
    static let every: TimeInterval = 3600
    var id: String { Self.checkId }
    var kinds: [Suggestion.Kind] { [.cleanupReview] }
    var interval: TimeInterval { Self.every }
    let report: @Sendable () async -> HousekeepingReport?

    func run(_ runner: any ProcessRunning, tools: ToolLocator) async -> CheckResult {
        guard let report = await report() else { return .notInstalled }
        let fact = CleanupReviewCheck.fact(needsReviewBytes: report.needsReviewBytes)
        return .facts(fact.map { [$0] } ?? [], skipped: 0)
    }
}

import Foundation
import MCProtocol

/// Runs the initiative checks (spec §17.1) one at a time and keeps the suggestions feed.
///
/// Each call runs at most one due check, the longest-waiting first. While the Studio is not
/// quiet (spec §16.1) only the disk pressure check runs, plus a check that has waited
/// `longestWait` past its due time, as housekeeping does. A failed check leaves the feed as
/// it was and logs one line, written by the host; the schedule then holds it off for at
/// least `CheckSchedule.failureRetry`. A tool that is not installed clears its kinds.
struct InitiativeRunner: Sendable {
    /// A check this long past due runs even when the Studio is busy (spec §16.1).
    static let longestWait: TimeInterval = 12 * 3600
    /// The checks that run whatever the Studio is doing.
    static let busyChecks: Set<String> = [DiskPressureInitiative.checkId]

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
    /// recorded before a restart whose date is not finite are dropped.
    func schedule(startedAt: Date, lastRuns: [String: CheckSchedule.Run] = [:]) -> CheckSchedule {
        let intervals = Dictionary(checks.map { ($0.id, $0.interval) }, uniquingKeysWith: { first, _ in first })
        return CheckSchedule(
            intervals: intervals, startedAt: startedAt, lastRuns: lastRuns.filter { $0.value.at.timeIntervalSince1970.isFinite })
    }

    /// Runs the one check due next, if any, and records it in `schedule`. True when the feed
    /// changed. A clock that is not finite runs nothing.
    func runDue(_ schedule: inout CheckSchedule, now: Date, isQuiet: Bool) async -> Bool {
        guard now.timeIntervalSince1970.isFinite, let check = next(in: schedule, now: now, isQuiet: isQuiet) else { return false }
        let result = await check.run(runner, tools: tools)
        if case .failed = result {
            schedule.ran(check.id, at: now, failed: true)
        } else {
            schedule.ran(check.id, at: now, failed: false)
        }
        return apply(result, of: check, now: now)
    }

    /// The check to run now: the longest-waiting due one the Studio's state allows.
    private func next(in schedule: CheckSchedule, now: Date, isQuiet: Bool) -> (any InitiativeCheck)? {
        let overdue = Set(schedule.due(at: now.addingTimeInterval(-Self.longestWait)))
        let allowed = schedule.due(at: now).first { isQuiet || Self.busyChecks.contains($0) || overdue.contains($0) }
        return allowed.flatMap { id in checks.first { $0.id == id } }
    }

    /// Stores what a run found. The feed before and after are compared, all projects together.
    private func apply(_ result: CheckResult, of check: any InitiativeCheck, now: Date) -> Bool {
        let facts: [SuggestionFact]
        switch result {
        case .failed(let reason):
            log("initiative: \(check.id) failed: \(reason)")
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
/// scan (housekeeping off, or not yet run) there is nothing to review.
struct CleanupReviewInitiative: InitiativeCheck {
    /// How often the last scan is read: a scan runs every few hours.
    static let every: TimeInterval = 3600
    var id: String { "cleanup" }
    var kinds: [Suggestion.Kind] { [.cleanupReview] }
    var interval: TimeInterval { Self.every }
    let report: @Sendable () async -> HousekeepingReport?

    func run(_ runner: any ProcessRunning, tools: ToolLocator) async -> CheckResult {
        guard let report = await report() else { return .notInstalled }
        let fact = CleanupReviewCheck.fact(needsReviewBytes: report.needsReviewBytes)
        return .facts(fact.map { [$0] } ?? [], skipped: 0)
    }
}

/// Runs a check's command through `/usr/bin/env` with a fixed `PATH`, so a package manager
/// that is a Node or Python script finds its interpreter in Homebrew's prefix. Only `PATH` is
/// set; the arguments are passed as they are. An executable that is not an absolute path, or
/// holds `=`, is refused unrun: `env` would read it as an option or a variable.
struct FixedPathRunner: ProcessRunning {
    static let env = URL(fileURLWithPath: "/usr/bin/env")
    static let path = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    let base: any ProcessRunning

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        let tool = executable.path(percentEncoded: false)
        guard tool.hasPrefix("/"), !tool.contains("=") else { throw ProcessRunnerError.invalidArgument }
        return try await base.run(Self.env, ["PATH=" + Self.path, tool] + args, stdin: stdin)
    }
}

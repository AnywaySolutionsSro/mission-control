import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A check that answers from a script (the last answer repeats) and records each run. With a
/// gate, each run waits until the gate opens, and the check counts how many runs overlap.
final class ScriptedCheck: InitiativeCheck, Sendable {
    let id: String
    let kinds: [Suggestion.Kind]
    let interval: TimeInterval
    private let script: Mutex<[CheckResult]>
    private let state = Mutex((runs: 0, inFlight: 0, maxInFlight: 0, background: [Bool]()))
    private let gate: CheckGate?

    init(_ id: String, kinds: [Suggestion.Kind] = [.brewFormula], interval: TimeInterval = 3600, gate: CheckGate? = nil,
         _ results: CheckResult...) {
        self.id = id
        self.kinds = kinds
        self.interval = interval
        self.gate = gate
        script = Mutex(results)
    }

    var runs: Int { state.withLock { $0.runs } }
    var maxInFlight: Int { state.withLock { $0.maxInFlight } }
    /// For each run, whether it ran as a forced check: at background priority.
    var background: [Bool] { state.withLock { $0.background } }

    func then(_ results: CheckResult...) {
        script.withLock { $0 = results }
    }

    func run(_ runner: any ProcessRunning, tools: ToolLocator) async -> CheckResult {
        let background = CheckPriority.isBackground && Task.currentPriority == .background
        state.withLock {
            $0.runs += 1; $0.inFlight += 1; $0.maxInFlight = max($0.maxInFlight, $0.inFlight); $0.background.append(background)
        }
        await gate?.wait()
        state.withLock { $0.inFlight -= 1 }
        return script.withLock { results in results.count > 1 ? results.removeFirst() : results.first ?? .facts([], skipped: 0) }
    }
}

/// Holds runs until opened.
final class CheckGate: Sendable {
    private let open = Mutex(false)

    func release() { open.withLock { $0 = true } }

    func wait() async {
        while !open.withLock({ $0 }) { await Task.yield() }
    }
}

/// Fixed facts for the loop's tests.
enum InitiativeFacts {
    static func formula(_ name: String, urgency: Suggestion.Urgency = .info, projectPath: String? = nil) -> SuggestionFact {
        SuggestionFact(
            kind: .brewFormula, subject: name, projectPath: projectPath, title: "Update \(name)", detail: "1 → 2 (Homebrew)",
            urgency: urgency, facts: "1->2", action: .runUpdate(command: ["/opt/homebrew/bin/brew", "upgrade", "--formula", name]))
    }

    static func environment(_ subject: String, projectPath: String) -> SuggestionFact {
        SuggestionFact(
            kind: .environment, subject: subject, projectPath: projectPath, title: "Hook \(subject) has no file",
            detail: "Open the Doctor.", urgency: .soon, facts: subject, action: .openDoctor(prompt: "Fix \(subject)"))
    }
}

@Suite struct InitiativeRunnerTests {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let store: SuggestionStore
    let logs = SupervisorLogs()

    init() throws {
        store = SuggestionStore(store: try Store(path: ":memory:"))
    }

    func runner(_ checks: [any InitiativeCheck], process: any ProcessRunning = CheckRunner("")) -> InitiativeRunner {
        let logs = logs
        return InitiativeRunner(
            checks: checks, runner: process, tools: InitiativeFixtures.homebrew, store: store,
            log: { line in logs.withLock { $0.append(line) } })
    }

    var lines: [String] { logs.withLock { $0 } }

    func feed(_ now: Date = t0) throws -> [String] {
        try store.visible(now: now, projectPath: nil).items.map(\.id)
    }

    @Test func oneDueCheckRunsPerTickAndOnlyWhenQuiet() async throws {
        let a = ScriptedCheck("a", .facts([InitiativeFacts.formula("ripgrep")], skipped: 0))
        let b = ScriptedCheck("b", kinds: [.npmGlobal], .facts([], skipped: 0))
        let loop = runner([a, b])
        var schedule = loop.schedule(startedAt: Self.t0)
        #expect(await loop.runDue(&schedule, now: Self.t0, isQuiet: false) == false)
        #expect(a.runs + b.runs == 0)
        #expect(await loop.runDue(&schedule, now: Self.t0, isQuiet: true))
        #expect((a.runs, b.runs) == (1, 0))
        #expect(try feed() == ["brewFormula:ripgrep"])
        // The second check is still due; the first is not, so the next tick runs only the second.
        #expect(await loop.runDue(&schedule, now: Self.t0, isQuiet: true) == false)
        #expect((a.runs, b.runs) == (1, 1))
        #expect(await loop.runDue(&schedule, now: Self.t0, isQuiet: true) == false)
        #expect((a.runs, b.runs) == (1, 1))
        #expect(schedule.lastRuns["a"] == CheckSchedule.Run(at: Self.t0, failed: false))
    }

    @Test func aCheckNotReadyStaysDueAndTheNextOneRunsInItsPlace() async throws {
        let empty = AgentCliInitiative(agents: { [] })
        let brew = ScriptedCheck("brew", .facts([InitiativeFacts.formula("ripgrep")], skipped: 0))
        let loop = runner([empty, brew])
        var schedule = loop.schedule(startedAt: Self.t0)
        #expect(await loop.runDue(&schedule, now: Self.t0, isQuiet: true))
        #expect(brew.runs == 1 && schedule.lastRuns["agents"] == nil)
        #expect(schedule.due(at: Self.t0) == ["agents"])
        // Busy: the agents' check may run, is not ready, and nothing else may run.
        #expect(await loop.runDue(&schedule, now: Self.t0, isQuiet: false) == false)
        #expect(schedule.lastRuns["agents"] == nil && lines.isEmpty)
    }

    @Test func aCheckThatRunsAtStartIgnoresItsSavedRun() {
        let environment = EnvironmentInitiative(sources: .none, agents: { [] }, sessionState: { _ in nil })
        let brew = ScriptedCheck("brew", .facts([], skipped: 0))
        let saved = [environment.id: CheckSchedule.Run(at: Self.t0, failed: false), brew.id: CheckSchedule.Run(at: Self.t0, failed: false)]
        let schedule = runner([environment, brew]).schedule(startedAt: Self.t0.addingTimeInterval(60), lastRuns: saved)
        #expect(environment.runsAtStart && !brew.runsAtStart)
        #expect(schedule.due(at: Self.t0.addingTimeInterval(60)) == ["environment"])
        #expect(schedule.lastRuns[brew.id] != nil && schedule.lastRuns[environment.id] == nil)
    }

    @Test func diskPressureIsCheckedEvenWhenBusy() async throws {
        let disk = DiskPressureInitiative(volume: { (total: 1_000_000_000_000, free: 3_000_000_000) })
        let brew = ScriptedCheck("brew", .facts([InitiativeFacts.formula("ripgrep")], skipped: 0))
        let loop = runner([brew, disk])
        var schedule = loop.schedule(startedAt: Self.t0)
        #expect(await loop.runDue(&schedule, now: Self.t0, isQuiet: false))
        #expect(brew.runs == 0)
        let items = try store.visible(now: Self.t0, projectPath: nil).items
        #expect(items.map(\.id) == ["diskPressure:home"])
        #expect(items.first?.urgency == .urgent)
        #expect(items.first?.action == .reviewCleanup)
    }

    @Test func aCheckOverdueByTwelveHoursRunsEvenWhenBusyAtBackgroundPriority() async throws {
        let brew = ScriptedCheck("brew", .facts([InitiativeFacts.formula("ripgrep")], skipped: 0))
        let loop = runner([brew])
        var schedule = loop.schedule(startedAt: Self.t0)
        #expect(await loop.runDue(&schedule, now: Self.t0.addingTimeInterval(InitiativeRunner.longestWait - 1), isQuiet: false) == false)
        #expect(brew.runs == 0)
        // Other heavy work (a housekeeping scan) holds a forced check back.
        let due = Self.t0.addingTimeInterval(InitiativeRunner.longestWait)
        #expect(await loop.runDue(&schedule, now: due, isQuiet: false, heavyWork: true) == false)
        #expect(brew.runs == 0)
        #expect(await loop.runDue(&schedule, now: due, isQuiet: false))
        #expect(brew.background == [true])
        // A check run at a quiet moment, and the disk check on a busy Studio, are not forced.
        let quietCheck = ScriptedCheck("quiet", .facts([], skipped: 0))
        var quietSchedule = runner([quietCheck]).schedule(startedAt: Self.t0)
        _ = await runner([quietCheck]).runDue(&quietSchedule, now: Self.t0, isQuiet: true)
        #expect(quietCheck.background == [false])
        let disk = ScriptedCheck("disk", kinds: [.diskPressure], .facts([], skipped: 0))
        var diskSchedule = runner([disk]).schedule(startedAt: Self.t0)
        _ = await runner([disk]).runDue(&diskSchedule, now: Self.t0, isQuiet: false, heavyWork: true)
        #expect(disk.background == [false])
    }

    @Test func afterThirtySixHoursOffNothingIsForcedAtLaunch() async throws {
        let brew = ScriptedCheck("brew", interval: 86_400, .facts([], skipped: 0))
        let loop = runner([brew])
        // The last run was 36 hours before this launch: due 12 hours before it.
        var schedule = loop.schedule(
            startedAt: Self.t0, lastRuns: ["brew": CheckSchedule.Run(at: Self.t0.addingTimeInterval(-36 * 3600), failed: false)])
        #expect(await loop.runDue(&schedule, now: Self.t0, isQuiet: false) == false)
        #expect(await loop.runDue(&schedule, now: Self.t0.addingTimeInterval(InitiativeRunner.longestWait - 1), isQuiet: false) == false)
        #expect(brew.runs == 0)
        _ = await loop.runDue(&schedule, now: Self.t0.addingTimeInterval(InitiativeRunner.longestWait), isQuiet: false)
        #expect(brew.background == [true])
        // At a quiet moment it would have run at launch.
        let again = ScriptedCheck("brew", interval: 86_400, .facts([], skipped: 0))
        var quiet = runner([again]).schedule(
            startedAt: Self.t0, lastRuns: ["brew": CheckSchedule.Run(at: Self.t0.addingTimeInterval(-36 * 3600), failed: false)])
        _ = await runner([again]).runDue(&quiet, now: Self.t0, isQuiet: true)
        #expect(again.runs == 1)
    }

    @Test func cleanUpItemsStayWhileThereIsNoScanYet() async throws {
        let report = Mutex<HousekeepingReport?>(InitiativeAdapterTests.report(3_000_000_000))
        let loop = runner([CleanupReviewInitiative(report: { report.withLock { $0 } })])
        var schedule = loop.schedule(startedAt: Self.t0)
        #expect(await loop.runDue(&schedule, now: Self.t0, isQuiet: true))
        report.withLock { $0 = nil }
        let t1 = Self.t0.addingTimeInterval(CleanupReviewInitiative.every)
        #expect(await loop.runDue(&schedule, now: t1, isQuiet: true) == false)
        #expect(try feed(t1) == ["cleanupReview:leftovers"])
        #expect(schedule.lastRuns["cleanup"] == CheckSchedule.Run(at: t1, failed: false))
    }

    @Test func theStoreRefusesATimeThatIsNotFinite() throws {
        for now in [Date(timeIntervalSince1970: .nan), Date(timeIntervalSince1970: .infinity)] {
            #expect(throws: StoreError.invalid("a suggestion time must be finite")) {
                try store.replace(kind: .brewFormula, with: [InitiativeFacts.formula("ripgrep")], now: now)
            }
        }
        #expect(try feed().isEmpty)
    }

    @Test func aFailedCheckKeepsTheOldItemsAndLogsOnce() async throws {
        let brew = ScriptedCheck("brew", interval: 3600, .facts([InitiativeFacts.formula("ripgrep")], skipped: 0))
        let loop = runner([brew])
        var schedule = loop.schedule(startedAt: Self.t0)
        _ = await loop.runDue(&schedule, now: Self.t0, isQuiet: true)
        brew.then(.failed("brew timed out"))
        let t1 = Self.t0.addingTimeInterval(3600)
        #expect(await loop.runDue(&schedule, now: t1, isQuiet: true) == false)
        #expect(try feed(t1) == ["brewFormula:ripgrep"])
        #expect(lines == ["initiative: brew failed: brew timed out"])
        // A failed check waits for the failure retry: the next ticks neither run it nor log.
        for hours in 2...6 {
            _ = await loop.runDue(&schedule, now: Self.t0.addingTimeInterval(TimeInterval(hours) * 3600), isQuiet: true)
        }
        #expect(brew.runs == 2)
        #expect(lines.count == 1)
        #expect(schedule.lastRuns["brew"] == CheckSchedule.Run(at: t1, failed: true))
    }

    @Test func droppedEntriesAreLoggedAndAMissingToolClearsItsKinds() async throws {
        let brew = ScriptedCheck(
            "brew", kinds: [.brewFormula, .brewCask], .facts([InitiativeFacts.formula("ripgrep")], skipped: 3))
        let loop = runner([brew])
        var schedule = loop.schedule(startedAt: Self.t0)
        _ = await loop.runDue(&schedule, now: Self.t0, isQuiet: true)
        #expect(lines == ["initiative: brew dropped 3 entries that failed validation"])
        brew.then(.notInstalled)
        let t1 = Self.t0.addingTimeInterval(3600)
        #expect(await loop.runDue(&schedule, now: t1, isQuiet: true))
        #expect(try feed(t1).isEmpty)
        #expect(lines.count == 1)
    }

    @Test func aFactOfAnotherKindIsNotStoredAndAnUnchangedFeedIsNotAChange() async throws {
        let foreign = SuggestionFact(
            kind: .macOSUpdate, subject: "x", projectPath: nil, title: "x", detail: "x", urgency: .urgent, facts: "1",
            action: .openSoftwareUpdate)
        let brew = ScriptedCheck("brew", .facts([InitiativeFacts.formula("ripgrep"), foreign], skipped: 0))
        let loop = runner([brew])
        var schedule = loop.schedule(startedAt: Self.t0)
        #expect(await loop.runDue(&schedule, now: Self.t0, isQuiet: true))
        #expect(try feed() == ["brewFormula:ripgrep"])
        let t1 = Self.t0.addingTimeInterval(3600)
        #expect(await loop.runDue(&schedule, now: t1, isQuiet: true) == false)
        #expect(brew.runs == 2)
    }

    @Test func aClockThatIsNotFiniteRunsNothing() async {
        let brew = ScriptedCheck("brew", .facts([], skipped: 0))
        let loop = runner([brew])
        var schedule = loop.schedule(startedAt: Self.t0)
        for now in [Date(timeIntervalSince1970: .nan), Date(timeIntervalSince1970: .infinity), .distantFuture.addingTimeInterval(.infinity)] {
            #expect(await loop.runDue(&schedule, now: now, isQuiet: true) == false)
        }
        #expect(brew.runs == 0)
    }

    @Test func aStoreThatCannotBeWrittenIsLoggedAndNotAChange() async throws {
        let broken = try Store(path: ":memory:")
        try broken.withDatabase { db in try db.execute("DROP TABLE supervisor_suggestions") }
        let logs = logs
        let loop = InitiativeRunner(
            checks: [ScriptedCheck("brew", .facts([InitiativeFacts.formula("ripgrep")], skipped: 0))], runner: CheckRunner(""),
            tools: InitiativeFixtures.none, store: SuggestionStore(store: broken),
            log: { line in logs.withLock { $0.append(line) } })
        var schedule = loop.schedule(startedAt: Self.t0)
        #expect(await loop.runDue(&schedule, now: Self.t0, isQuiet: true) == false)
        #expect(lines.count == 1 && lines[0].hasPrefix("initiative: could not store what brew found"))
    }

    @Test func theScheduleTakesEachChecksIntervalAndTheFirstOfARepeatedId() async {
        let first = ScriptedCheck("same", interval: 60, .facts([], skipped: 0))
        let second = ScriptedCheck("same", interval: 7200, .facts([], skipped: 0))
        let loop = runner([first, second])
        var schedule = loop.schedule(startedAt: Self.t0)
        _ = await loop.runDue(&schedule, now: Self.t0, isQuiet: true)
        #expect((first.runs, second.runs) == (1, 0))
        #expect(schedule.due(at: Self.t0.addingTimeInterval(60)) == ["same"])
    }

    @Test func persistedRunsAreKeptAndNonFiniteOnesDropped() {
        let loop = runner([ScriptedCheck("a", .facts([], skipped: 0)), ScriptedCheck("b", .facts([], skipped: 0))])
        let earlier = Self.t0.addingTimeInterval(-60)
        let schedule = loop.schedule(startedAt: Self.t0, lastRuns: [
            "a": CheckSchedule.Run(at: earlier, failed: false),
            "b": CheckSchedule.Run(at: Date(timeIntervalSince1970: .infinity), failed: false),
        ])
        #expect(schedule.lastRuns == ["a": CheckSchedule.Run(at: earlier, failed: false)])
        #expect(schedule.due(at: Self.t0) == ["b"])
    }
}

/// The checks of G3 as the loop runs them: macOS updates, disk pressure, clean-up to review.
@Suite struct InitiativeAdapterTests {
    static let listing = """
        Software Update Tool

        Finding available software
        Software Update found the following new or updated software:
        * Label: macOS Sequoia 15.7.2 Security Response-15.7.2
        \tTitle: macOS Sequoia 15.7.2 Security Response, Version: 15.7.2, Size: 654321KiB, Recommended: YES, Action: restart,
        * Label: bad;label
        \tTitle: Nope, Version: 1,
        """
    static let sbin = ToolLocator(isExecutable: { $0 == MacOSUpdateCheck.executable })

    @Sendable static func report(_ bytes: Int64) -> HousekeepingReport {
        HousekeepingReport(scannedAt: Date(timeIntervalSince1970: 0), volumeTotalBytes: nil, volumeFreeBytes: nil,
                           items: [], totals: [], isComplete: true, lastCleanup: nil, needsReviewBytes: bytes)
    }

    @Test func macOSUpdatesRunTheFixedCommandOnTheirOwnRunner() async {
        let own = CheckRunner(Self.listing)
        let shared = CheckRunner("")
        let check = MacOSUpdateInitiative(runner: own)
        #expect(check.id == "macOS" && check.kinds == [.macOSUpdate] && check.interval == MacOSUpdateCheck.interval)
        let result = await check.run(shared, tools: Self.sbin)
        #expect(shared.calls.isEmpty)
        #expect(own.calls == [CheckRunner.Call(executable: "/usr/sbin/softwareupdate", args: ["--list"])])
        guard case .facts(let facts, let skipped) = result else { Issue.record("\(result)"); return }
        #expect(facts.map(\.title) == ["macOS Sequoia 15.7.2 Security Response is available"])
        #expect(facts.first?.urgency == .urgent)
        #expect(skipped == 1)
    }

    @Test func macOSUpdateFailuresAreTheHostsOwnWords() async {
        let check = { (reply: CheckRunner.Reply) in MacOSUpdateInitiative(runner: CheckRunner(reply)) }
        #expect(await check(.output(status: 0, stdout: Data())).run(CheckRunner(""), tools: InitiativeFixtures.none) == .notInstalled)
        let cases: [(CheckRunner.Reply, String)] = [
            (.error(ProcessRunnerError.timedOut), "softwareupdate timed out"),
            (.error(ProcessRunnerError.outputTooLarge), "softwareupdate printed more than 1048576 bytes"),
            (.error(CocoaError(.fileNoSuchFile)), "softwareupdate could not run"),
            (.output(status: 77, stdout: Data("secret-looking output".utf8)), "softwareupdate exited with status 77"),
            (.output(status: 0, stdout: Data(count: CheckLimits.outputLimit + 1)), "softwareupdate printed more than 1048576 bytes"),
        ]
        for (reply, reason) in cases {
            #expect(await check(reply).run(CheckRunner(""), tools: Self.sbin) == .failed(reason))
        }
        #expect(await check(.output(status: 0, stdout: Data("No new software available.\n".utf8))).run(CheckRunner(""), tools: Self.sbin)
            == .facts([], skipped: 0))
    }

    @Test func diskPressureUsesTheLowDiskThresholdAndFailsWhenTheSpaceIsUnknown() async {
        let tools = InitiativeFixtures.none
        let roomy = DiskPressureInitiative(volume: { (total: 1_000_000_000_000, free: 400_000_000_000) })
        #expect(roomy.id == "disk" && roomy.kinds == [.diskPressure] && roomy.interval == DiskPressureCheck.interval)
        #expect(await roomy.run(CheckRunner(""), tools: tools) == .facts([], skipped: 0))
        // 5% of 1 TB is 50 GB; 40 GB free is under it, not under half of it.
        let low = await DiskPressureInitiative(volume: { (total: 1_000_000_000_000, free: 40_000_000_000) }).run(CheckRunner(""), tools: tools)
        #expect(low == .facts([DiskPressureCheck.fact(free: 40_000_000_000, total: 1_000_000_000_000, threshold: 50_000_000_000)!], skipped: 0))
        #expect(await DiskPressureInitiative(volume: { nil }).run(CheckRunner(""), tools: tools)
            == .failed("the free space of the Studio could not be read"))
        let extreme = await DiskPressureInitiative(volume: { (total: .max, free: .min) }).run(CheckRunner(""), tools: tools)
        guard case .facts(let facts, _) = extreme else { Issue.record("\(extreme)"); return }
        #expect(facts.first?.urgency == .urgent)
    }

    @Test func cleanUpToReviewReadsTheLastScan() async {
        let tools = InitiativeFixtures.none
        let report = Self.report
        let check = CleanupReviewInitiative(report: { report(3_000_000_000) })
        #expect(check.id == "cleanup" && check.kinds == [.cleanupReview] && check.interval == CleanupReviewInitiative.every)
        #expect(await check.run(CheckRunner(""), tools: tools) == .facts([CleanupReviewCheck.fact(needsReviewBytes: 3_000_000_000)!], skipped: 0))
        #expect(await CleanupReviewInitiative(report: { report(10) }).run(CheckRunner(""), tools: tools) == .facts([], skipped: 0))
        #expect(await CleanupReviewInitiative(report: { nil }).run(CheckRunner(""), tools: tools) == .notInstalled)
    }

    @Test func theStandardChecksAreThePackageSystemDiskAndAgentOnes() {
        let checks = InitiativeSetup.standardChecks(app: SupervisorAppAccess(), macOSRunner: CheckRunner(""))
        #expect(checks.map(\.id) == ["brew", "npm", "pnpm", "pip", "macOS", "disk", "cleanup", "agents", "environment"])
        #expect(Set(checks.map(\.id)).count == checks.count)
        #expect(InitiativeSetup.tickInterval == .seconds(300))
    }
}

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
    private let state = Mutex((runs: 0, inFlight: 0, maxInFlight: 0))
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

    func then(_ results: CheckResult...) {
        script.withLock { $0 = results }
    }

    func run(_ runner: any ProcessRunning, tools: ToolLocator) async -> CheckResult {
        state.withLock { $0.runs += 1; $0.inFlight += 1; $0.maxInFlight = max($0.maxInFlight, $0.inFlight) }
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

    @Test func aCheckOverdueByTwelveHoursRunsEvenWhenBusy() async throws {
        let brew = ScriptedCheck("brew", .facts([InitiativeFacts.formula("ripgrep")], skipped: 0))
        let loop = runner([brew])
        var schedule = loop.schedule(startedAt: Self.t0)
        #expect(await loop.runDue(&schedule, now: Self.t0.addingTimeInterval(InitiativeRunner.longestWait - 1), isQuiet: false) == false)
        #expect(brew.runs == 0)
        #expect(await loop.runDue(&schedule, now: Self.t0.addingTimeInterval(InitiativeRunner.longestWait), isQuiet: false))
        #expect(brew.runs == 1)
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
        let report: @Sendable (Int64) -> HousekeepingReport = { bytes in
            HousekeepingReport(scannedAt: Date(timeIntervalSince1970: 0), volumeTotalBytes: nil, volumeFreeBytes: nil,
                               items: [], totals: [], isComplete: true, lastCleanup: nil, needsReviewBytes: bytes)
        }
        let check = CleanupReviewInitiative(report: { report(3_000_000_000) })
        #expect(check.id == "cleanup" && check.kinds == [.cleanupReview] && check.interval == CleanupReviewInitiative.every)
        #expect(await check.run(CheckRunner(""), tools: tools) == .facts([CleanupReviewCheck.fact(needsReviewBytes: 3_000_000_000)!], skipped: 0))
        #expect(await CleanupReviewInitiative(report: { report(10) }).run(CheckRunner(""), tools: tools) == .facts([], skipped: 0))
        #expect(await CleanupReviewInitiative(report: { nil }).run(CheckRunner(""), tools: tools) == .notInstalled)
    }

    @Test func theStandardChecksAreThePackageSystemAndDiskOnes() {
        let checks = InitiativeSetup.standardChecks(app: SupervisorAppAccess(), macOSRunner: CheckRunner(""))
        #expect(checks.map(\.id) == ["brew", "npm", "pnpm", "pip", "macOS", "disk", "cleanup"])
        #expect(Set(checks.map(\.id)).count == checks.count)
        #expect(InitiativeSetup.tickInterval == .seconds(300))
    }

    @Test func aCheckCommandRunsWithAFixedPathThroughEnv() async throws {
        let base = CheckRunner("[]")
        let runner = FixedPathRunner(base: base)
        _ = try await runner.run(URL(fileURLWithPath: "/opt/homebrew/bin/npm"), ["outdated", "-g", "--json"], stdin: nil)
        #expect(base.calls == [CheckRunner.Call(
            executable: "/usr/bin/env",
            args: ["PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "/opt/homebrew/bin/npm", "outdated", "-g", "--json"])])
        // An executable that env could read as a variable or an option is refused unrun.
        for bad in [URL(string: "relative/npm")!, URL(string: "-i")!, URL(fileURLWithPath: "/opt/x=y/npm")] {
            await #expect(throws: ProcessRunnerError.invalidArgument) {
                _ = try await runner.run(bad, [], stdin: nil)
            }
        }
        #expect(base.calls.count == 1)
    }
}

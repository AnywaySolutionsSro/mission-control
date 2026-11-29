import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

private extension Double {
    var h: TimeInterval { self * 3600 }
    var d: TimeInterval { self * 86_400 }
}

private extension Int {
    var h: TimeInterval { Double(self) * 3600 }
    var d: TimeInterval { Double(self) * 86_400 }
}

/// Ideas the supervisor proposes by itself: once a day at most, for active projects that
/// changed, on Haiku, within a daily ceiling and never past the warning threshold.
@Suite(.realProcesses) struct ScheduledIdeasTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    let now = ScheduledIdeasTests.now

    func p(_ path: String, head: String?, last: String?, ranAgo: TimeInterval?, activeAgo: TimeInterval?) -> ScheduledIdeasPolicy.Project {
        ScheduledIdeasPolicy.Project(
            path: path, head: head, lastIdeasHead: last, lastIdeasAt: ranAgo.map { now.addingTimeInterval(-$0) },
            lastActivity: activeAgo.map { now.addingTimeInterval(-$0) })
    }

    var dueProject: ScheduledIdeasPolicy.Project { p("a", head: "2", last: "1", ranAgo: 25.h, activeAgo: 1.d) }

    // MARK: - The policy

    @Test func onlyActiveChangedProjectsNotRunTodayAreDue() {
        #expect(ScheduledIdeasPolicy.due([
            p("a", head: "2", last: "1", ranAgo: 25.h, activeAgo: 1.d), p("b", head: "1", last: "1", ranAgo: 30.h, activeAgo: 1.d),
            p("c", head: "2", last: "1", ranAgo: 2.h, activeAgo: 1.d), p("d", head: "2", last: "1", ranAgo: 30.h, activeAgo: 9.d),
        ], spentTodayUSD: 0, now: now) == ["a"])
    }

    @Test func nothingIsDueAtTheDailyCeiling() {
        #expect(ScheduledIdeasPolicy.due([dueProject], spentTodayUSD: 1.50, now: now).isEmpty)
        // A run may start only when its whole cap still fits under the ceiling.
        #expect(ScheduledIdeasPolicy.due([dueProject], spentTodayUSD: 1.21, now: now).isEmpty)
        #expect(ScheduledIdeasPolicy.due([dueProject], spentTodayUSD: 1.20, now: now) == ["a"])
    }

    @Test func aSpendThatIsNotANumberStartsNothing() {
        for spent in [Double.nan, .infinity, -.infinity, -1] {
            #expect(ScheduledIdeasPolicy.due([dueProject], spentTodayUSD: spent, now: now).isEmpty)
        }
    }

    @Test func theLeastRecentlyRunComesFirst() {
        let due = ScheduledIdeasPolicy.due([
            p("b", head: "2", last: "1", ranAgo: 30.h, activeAgo: 1.d), p("a", head: "2", last: "1", ranAgo: 50.h, activeAgo: 1.d),
            p("d", head: "2", last: nil, ranAgo: nil, activeAgo: 1.d), p("c", head: "2", last: nil, ranAgo: nil, activeAgo: 1.d),
        ], spentTodayUSD: 0, now: now)
        #expect(due == ["c", "d", "a", "b"])
    }

    @Test func whatCannotBeKnownIsNotDue() {
        #expect(ScheduledIdeasPolicy.due([
            // No HEAD (not a repository, or unreadable): nothing tells that it changed.
            p("a", head: nil, last: "1", ranAgo: 30.h, activeAgo: 1.d),
            // No activity known: not active.
            p("b", head: "2", last: "1", ranAgo: 30.h, activeAgo: nil),
            // A last run in the future (the clock moved back): not a day ago.
            p("c", head: "2", last: "1", ranAgo: -2.h, activeAgo: 1.d),
            // Exactly seven days ago is still active; exactly a day ago is a day.
            p("d", head: "2", last: "1", ranAgo: 24.h, activeAgo: 7.d),
            // Activity after now is unknown.
            p("e", head: "2", last: "1", ranAgo: 30.h, activeAgo: -1.h),
        ], spentTodayUSD: 0, now: now) == ["d"])
    }

    @Test func theValuesAreTheRulings() {
        #expect(ScheduledIdeasPolicy.dailyCeilingUSD == 1.50)
        #expect(ScheduledIdeasPolicy.maxIdeas == 3)
        #expect(ScheduledIdeasPolicy.minInterval == 86_400)
        #expect(ScheduledIdeasPolicy.activeWithin == 7 * 86_400)
        #expect(SupervisorRunKind.ideas.model(.scheduled) == "claude-haiku-5-5")
        #expect(SupervisorRunKind.ideas.runCapUSD(.scheduled) == 0.30)
        #expect(SupervisorRunKind.ideas.model(.onDemand) == "claude-sonnet-5-5")
        #expect(SupervisorRunKind.ideas.runCapUSD(.onDemand) == 1.00)
        for kind in SupervisorRunKind.allCases where kind != .ideas {
            for origin in [SupervisorRunOrigin.onDemand, .scheduled] {
                #expect(kind.model(origin) == kind.model)
                #expect(kind.runCapUSD(origin) == kind.runCapUSD)
            }
        }
    }

    @Test func theIdeaLimitBoundsWhatIsKept() throws {
        let items = (1...5).map { Responses.idea("Idea \($0)") }
        #expect(try IdeaSchema.validate(.object(["ideas": .array(items)]), limit: 2).map(\.title) == ["Idea 1", "Idea 2"])
        #expect(try IdeaSchema.validate(.object(["ideas": .array(items)])).count == 3)
        #expect(try IdeaSchema.validate(.object(["ideas": .array(items)]), limit: 0).isEmpty)
    }

    // MARK: - The service

    @Test func aScheduledIdeasRunUsesHaikuAtThirtyCentsAndKeepsThreeIdeas() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now.addingTimeInterval(-3600))
        h.http.enqueue(.reply(Responses.ideas((1...4).map { Responses.idea("Idea \($0)") })))
        #expect(await h.service.runScheduledIdeasIfDue() == [h.path])
        await h.service.waitForRuns()
        let request = try #require(h.http.requests.first)
        #expect(request.json["model"] == .string("claude-haiku-5-5"))
        let stored = try SupervisorStore(store: h.store).openIdeas(projectPath: h.path)
        #expect(stored.count == 3)
        let rows = try h.store.rawDatabase.query("SELECT model, origin, kind, status FROM supervisor_runs") {
            [try $0.text(0), try $0.text(1), try $0.text(2), try $0.text(3)]
        }
        #expect(rows == [["claude-haiku-5-5", "scheduled", "ideas", "ok"]])
        #expect(try SupervisorStore(store: h.store).lastIdeasHead(projectPath: h.path) == ScheduledGit.head1)
        // The same day: nothing. A day later with the same HEAD: nothing. A new HEAD: again.
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
        h.clock.advance(by: 25.h)
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now.addingTimeInterval(-3600))
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
        // Read and found unchanged: the next look is an hour later, so a new commit waits for it.
        let probes = git.probes
        git.set(h.path, head: ScheduledGit.head2, committed: h.clock.now.addingTimeInterval(-3600))
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
        #expect(git.probes == probes)
        h.clock.advance(by: 1.h)
        h.http.enqueue(.reply(Responses.ideas([Responses.idea("Another")])))
        #expect(await h.service.runScheduledIdeasIfDue() == [h.path])
        await h.service.waitForRuns()
        #expect(try SupervisorStore(store: h.store).lastIdeasHead(projectPath: h.path) == ScheduledGit.head2)
    }

    @Test func aRunCapOfThirtyCentsStopsTheRun() async throws {
        // A first request that costs nearly the whole cap ($0.28 of Haiku input): no second fits,
        // where an on-demand run (Sonnet, $1) would go on.
        let expensive = Responses.message(
            [.object(["type": .string("tool_use"), "id": .string("t1"), "name": .string("list_dir"), "input": .object([:])])],
            stop: "tool_use", usage: Responses.usage(input: 270_000, output: 0))
        let git = ScheduledGit()
        let http = FakeHTTP([.reply(expensive)])
        let h = try ServiceHarness(http: http, git: git.fake)
        defer { h.cleanup() }
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        #expect(await h.service.runScheduledIdeasIfDue() == [h.path])
        await h.service.waitForRuns()
        #expect(http.requests.count == 1)
        let rows = try h.store.rawDatabase.query("SELECT status, error FROM supervisor_runs") { [try $0.text(0), try $0.optionalText(1) ?? ""] }
        #expect(rows == [["error", "the run reached its own spending cap"]])
    }

    @Test func anOnDemandIdeasRunIsUnchanged() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        h.http.enqueue(.reply(Responses.ideas((1...4).map { Responses.idea("Idea \($0)") })))
        #expect(await h.service.handle(.requestIdeas(projectPath: h.path), client: nil) == [])
        await h.service.waitForRuns()
        #expect(h.http.requests[0].json["model"] == .string("claude-sonnet-5-5"))
        #expect(try SupervisorStore(store: h.store).openIdeas(projectPath: h.path).count == 3)
        let origins = try h.store.rawDatabase.query("SELECT model, origin FROM supervisor_runs") { [try $0.text(0), try $0.text(1)] }
        #expect(origins == [["claude-sonnet-5-5", "onDemand"]])
        // An on-demand run counts as the day's run: nothing scheduled follows it that day.
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
    }

    @Test func pastTheWarningThresholdNothingScheduledStarts() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        try h.prefill(160)
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
        #expect(h.http.requests.isEmpty)
        #expect(git.probes == 0)
    }

    @Test func atTheDailyCeilingNothingScheduledStarts() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        // Yesterday's scheduled spending does not count; today's does, on-demand spending does not.
        try h.prefillScheduled(5, at: h.clock.now.addingTimeInterval(-1.d))
        try h.prefill(50)
        try h.prefillScheduled(1.25, at: h.clock.now)
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
        #expect(git.probes == 0)
        h.clock.advance(by: 1.d)
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        #expect(await h.service.runScheduledIdeasIfDue() == [h.path])
        await h.service.waitForRuns()
    }

    @Test func anUnreadableLedgerStartsNothing() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        try h.store.rawDatabase.execute("ALTER TABLE supervisor_runs RENAME COLUMN origin TO gone")
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
        #expect(h.logs.withLock { $0 }.contains { $0.hasPrefix("supervisor: scheduled ideas cannot read their records:") })
        // Runs in flight cannot be read either: none reads as stuck.
        #expect(await h.service.budgetSnapshot().reason == nil)
    }

    @Test func aHeadThatCannotBeRecordedIsLoggedAndTheDayStillCounts() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        try h.store.rawDatabase.execute(
            "CREATE TRIGGER no_heads BEFORE INSERT ON supervisor_ideas_heads BEGIN SELECT RAISE(ABORT, 'broken'); END")
        h.http.enqueue(.reply(Responses.ideas([Responses.idea("One")])))
        #expect(await h.service.runScheduledIdeasIfDue() == [h.path])
        await h.service.waitForRuns()
        #expect(h.logs.withLock { $0 }.contains { $0.hasPrefix("supervisor: cannot record the HEAD an ideas run saw:") })
        // The ledger still holds the run: nothing more that day.
        h.clock.advance(by: 2.h)
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
    }

    @Test func theSwitchOffStartsNothing() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(budget: SupervisorBudgetConfig(billingDay: 1, scheduledIdeas: false), git: git.fake)
        defer { h.cleanup() }
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
        #expect(git.probes == 0 && h.http.requests.isEmpty)
        // Settings turn it on again.
        await h.service.reconfigure(budget: SupervisorBudgetConfig(billingDay: 1, scheduledIdeas: true))
        #expect(await h.service.runScheduledIdeasIfDue() == [h.path])
        await h.service.waitForRuns()
    }

    @Test func theSwitchIsOnByDefaultAndKeptInTheConfig() throws {
        #expect(SupervisorConfig.standard.scheduledIdeas)
        #expect(SupervisorBudgetConfig().scheduledIdeas)
        let older = try JSONDecoder().decode(SupervisorConfig.self, from: Data(#"{"enabled":true}"#.utf8))
        #expect(older.scheduledIdeas)
        var off = SupervisorConfig.standard
        off.scheduledIdeas = false
        let decoded = try JSONDecoder().decode(SupervisorConfig.self, from: JSONEncoder().encode(off))
        #expect(decoded == off && !decoded.scheduledIdeas)
        #expect(!SupervisorBudgetConfig(off).scheduledIdeas)
    }

    @Test func mutedOrSnoozedIdeasSpendNothing() async throws {
        let other = try TempProject(name: "other")
        defer { other.cleanup() }
        let git = ScheduledGit()
        let mine = try TempProject(name: "mine")
        defer { mine.cleanup() }
        let h2 = try ServiceHarness(git: git.fake, projects: [mine.info, other.info])
        defer { h2.cleanup() }
        for path in [mine.root.path, other.root.path] { git.set(path, head: ScheduledGit.head1, committed: h2.clock.now) }
        let feed = SuggestionStore(store: h2.store)
        // Ideas muted as a kind: nothing anywhere, and no git read.
        try feed.mute(kind: .idea, subject: nil)
        #expect(await h2.service.runScheduledIdeasIfDue().isEmpty)
        #expect(git.probes == 0)
        try feed.unmute(kind: .idea, subject: nil)
        // One idea muted (by its id) does not pause the project; the project muted by its path does.
        try feed.mute(kind: .idea, subject: UUID().uuidString)
        try feed.mute(kind: .idea, subject: mine.root.path)
        // The other project's ideas snoozed until tomorrow.
        try h2.store.rawDatabase.execute(
            """
            INSERT INTO supervisor_suggestions (id, kind, subject, project_path, title, detail, urgency, facts, action,
                first_seen, reported, snoozed_until) VALUES ('idea:x', 'idea', 'x', ?, 't', 'd', 'info', 'x', '{}', 0, 1, ?)
            """,
            [.text(other.root.path), .real(h2.clock.now.addingTimeInterval(1.d).timeIntervalSince1970)])
        #expect(await h2.service.runScheduledIdeasIfDue().isEmpty)
        // The snooze ends: the other project starts; the muted one never does.
        h2.clock.advance(by: 1.d + 1)
        for path in [mine.root.path, other.root.path] { git.set(path, head: ScheduledGit.head1, committed: h2.clock.now) }
        h2.http.enqueue(.reply(Responses.ideas([Responses.idea("One")])))
        #expect(await h2.service.runScheduledIdeasIfDue() == [other.root.path])
        await h2.service.waitForRuns()
        h2.clock.advance(by: 2.d)
        #expect(await h2.service.runScheduledIdeasIfDue().isEmpty)
    }

    @Test func withoutAKeyOrWithTheSupervisorOffNothingStarts() async throws {
        let git = ScheduledGit()
        let noKey = try ServiceHarness(keys: FakeKeys(nil), git: git.fake)
        defer { noKey.cleanup() }
        git.set(noKey.path, head: ScheduledGit.head1, committed: noKey.clock.now)
        #expect(await noKey.service.runScheduledIdeasIfDue().isEmpty)
        let off = try ServiceHarness(budget: SupervisorBudgetConfig(billingDay: 1, enabled: false), git: git.fake)
        defer { off.cleanup() }
        git.set(off.path, head: ScheduledGit.head1, committed: off.clock.now)
        #expect(await off.service.runScheduledIdeasIfDue().isEmpty)
        #expect(noKey.http.requests.isEmpty && off.http.requests.isEmpty)
        #expect(git.probes == 0)
    }

    @Test func oneProjectAtATimeAndABusyProjectIsSkipped() async throws {
        let other = try TempProject(name: "other")
        defer { other.cleanup() }
        let git = ScheduledGit()
        let http = FakeHTTP(hold: true)
        let first = try TempProject(name: "first")
        defer { first.cleanup() }
        let h = try ServiceHarness(http: http, git: git.fake, projects: [first.info, other.info])
        defer { h.cleanup() }
        git.set(first.root.path, head: ScheduledGit.head1, committed: h.clock.now)
        git.set(other.root.path, head: ScheduledGit.head1, committed: h.clock.now)
        // The first project is busy with an on-demand summary: the other one starts.
        #expect(await h.service.handle(.refreshProjectSummary(projectPath: first.root.path), client: nil) == [])
        #expect(await h.service.runScheduledIdeasIfDue() == [other.root.path])
        // While a scheduled run is in flight, no other starts.
        #expect(await eventually { http.held == 2 })
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
        http.release(10)
        await h.service.waitForRuns()
        #expect(await h.service.runScheduledIdeasIfDue() == [first.root.path])
        http.release(10)
        await h.service.waitForRuns()
    }

    @Test func aRecentSessionMakesAProjectActive() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        // The last commit is old, and a session of another project is recent: not active.
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now.addingTimeInterval(-30.d))
        try h.store.upsert(SessionInfo(
            id: "s-other", name: "other", projectPath: h.path + "-other", status: .idle, lastActivity: h.clock.now, task: nil))
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
        try h.store.upsert(SessionInfo(
            id: "s-1", name: "mine", projectPath: h.path, status: .idle, lastActivity: h.clock.now.addingTimeInterval(-2.d), task: nil))
        // Found inactive an hour ago: looked at again only now.
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
        h.clock.advance(by: 1.h)
        #expect(await h.service.runScheduledIdeasIfDue() == [h.path])
        await h.service.waitForRuns()
    }

    /// Sessions that cannot be read make no project active: an old commit alone is not.
    @Test func unreadableSessionsMakeNoProjectActive() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now.addingTimeInterval(-30.d))
        try h.store.upsert(SessionInfo(
            id: "s-1", name: "mine", projectPath: h.path, status: .idle, lastActivity: h.clock.now.addingTimeInterval(-2.d), task: nil))
        try h.store.rawDatabase.execute("ALTER TABLE session_titles RENAME TO session_titles_gone")
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
        #expect(h.http.requests.isEmpty)
    }

    /// While the API is rate limited a due project waits; once the backoff ends it starts.
    @Test func aRateLimitHoldsBackADueProject() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        h.http.enqueue(.reply(Responses.error(429)))
        _ = await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: nil)
        await h.service.waitForRuns()
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
        #expect(h.http.requests.count == 1)
        h.clock.advance(by: 61)
        h.http.enqueue(.reply(Responses.ideas([Responses.idea("One")])))
        #expect(await h.service.runScheduledIdeasIfDue() == [h.path])
        await h.service.waitForRuns()
    }

    /// A run whose start cannot be recorded in the ledger does not start.
    @Test func aRunThatCannotBeRecordedDoesNotStart() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        try h.store.rawDatabase.execute(
            "CREATE TRIGGER no_runs BEFORE INSERT ON supervisor_runs BEGIN SELECT RAISE(ABORT, 'broken'); END")
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
        #expect(h.http.requests.isEmpty)
    }

    /// A project listed twice is started once.
    @Test func aProjectListedTwiceStartsOnce() async throws {
        let git = ScheduledGit()
        let project = try TempProject(name: "twice")
        defer { project.cleanup() }
        let h = try ServiceHarness(git: git.fake, projects: [project.info, project.info])
        defer { h.cleanup() }
        git.set(project.root.path, head: ScheduledGit.head1, committed: h.clock.now)
        h.http.enqueue(.reply(Responses.ideas([Responses.idea("One")])))
        #expect(await h.service.runScheduledIdeasIfDue() == [project.root.path])
        await h.service.waitForRuns()
        #expect(h.http.requests.count == 1)
        let runs = try h.store.rawDatabase.query("SELECT COUNT(*) FROM supervisor_runs") { $0.int(0) }
        #expect(runs == [1])
    }

    @Test func gitOutputThatIsNotAHeadAndATimeIsNotDue() async throws {
        for answer in ["", "not-a-sha 1800000000", "\(ScheduledGit.head1) soon", "\(ScheduledGit.head1) 99999999999999999999",
                       "\(ScheduledGit.head1)", "\(ScheduledGit.head1) -5", "\(ScheduledGit.head1) 5 extra"] {
            let git = ScheduledGit()
            let h = try ServiceHarness(git: git.fake)
            defer { h.cleanup() }
            git.setRaw(h.path, answer)
            #expect(await h.service.runScheduledIdeasIfDue().isEmpty, "\(answer)")
            #expect(git.probes == 1)
        }
    }

    @Test func gitThatFailsIsNotDue() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        git.fail(h.path)
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
    }

    @Test func aProjectRunTodayIsNotProbed() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        #expect(await h.service.runScheduledIdeasIfDue() == [h.path])
        await h.service.waitForRuns()
        let probes = git.probes
        h.clock.advance(by: 2.h)
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
        #expect(git.probes == probes)
    }

    /// A service with an initiative loop (no checks) on `h`'s store, with `app` and `calendar`.
    static func loopService(_ h: ServiceHarness, git: ScheduledGit, app: SupervisorAppAccess, calendar: Calendar = TestCalendar.utc)
        -> SupervisorService
    {
        let clock = h.clock
        return SupervisorService(
            store: h.store, keys: h.keys, budget: SupervisorBudgetConfig(billingDay: 1), projects: { [h.project.info] },
            timeline: { _ in [] }, app: app, runner: git.fake, http: h.http, clock: { clock.now }, calendar: calendar,
            log: { _ in },
            initiative: InitiativeSetup(
                checks: [], runner: CheckRunner(""), tools: InitiativeFixtures.none,
                sleep: { try? await Task.sleep(for: .seconds(3600)) }))
    }

    @Test func theInitiativeTickStartsScheduledIdeasOnlyWhenQuiet() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        // Quiet answers in turn: false; true then false (asked again before ideas); heavy work; true twice.
        let answers = Mutex([false, true, false, true, true, true])
        let heavy = Mutex([false, false, false, true, false, false])
        var app = SupervisorAppAccess()
        app.quiet = { answers.withLock { $0.isEmpty ? false : $0.removeFirst() } }
        app.heavyWork = { heavy.withLock { $0.isEmpty ? false : $0.removeFirst() } }
        let service = Self.loopService(h, git: git, app: app)
        defer { service.stopInitiative() }
        await service.initiativeTick()
        #expect(git.probes == 0)
        // Quiet for the checks, but no longer when the ideas would start.
        await service.initiativeTick()
        #expect(git.probes == 0)
        // Heavy work (housekeeping) at the tick: not quiet.
        await service.initiativeTick()
        #expect(git.probes == 0)
        await service.initiativeTick()
        await service.waitForRuns()
        #expect(h.http.requests.count == 1)
        #expect(h.http.requests.first?.json["model"] == .string("claude-haiku-5-5"))
    }

    @Test func theDayFollowsTheServiceCalendar() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        var auckland = Calendar(identifier: .gregorian)
        auckland.timeZone = TimeZone(identifier: "Pacific/Auckland")!
        // 08:00 UTC is 21:00 in Auckland. $1.25 spent at 12:00 Auckland time, the day before in UTC.
        try h.prefillScheduled(1.25, at: h.clock.now.addingTimeInterval(-9.h))
        let service = Self.loopService(h, git: git, app: .quietForTests(true), calendar: auckland)
        defer { service.stopInitiative() }
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        #expect(await service.runScheduledIdeasIfDue().isEmpty)
        // In UTC the spending was yesterday's: the harness's service starts at once.
        #expect(await h.service.runScheduledIdeasIfDue() == [h.path])
        await h.service.waitForRuns()
    }

    @Test func aNewDayInAnotherTimeZoneHasRoomAgain() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        var auckland = Calendar(identifier: .gregorian)
        auckland.timeZone = TimeZone(identifier: "Pacific/Auckland")!
        try h.prefillScheduled(1.25, at: h.clock.now.addingTimeInterval(-9.h))
        let service = Self.loopService(h, git: git, app: .quietForTests(true), calendar: auckland)
        defer { service.stopInitiative() }
        // 01:00 the next day in Auckland.
        h.clock.advance(by: 4.h)
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        #expect(await service.runScheduledIdeasIfDue() == [h.path])
        await service.waitForRuns()
    }

    @Test func aFailedRunWaitsADayAndRunsAgainOnTheSameHead() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        h.http.enqueue(.reply(Responses.error(500)))
        #expect(await h.service.runScheduledIdeasIfDue() == [h.path])
        await h.service.waitForRuns()
        #expect(try SupervisorStore(store: h.store).lastIdeasHead(projectPath: h.path) == nil)
        h.clock.advance(by: 2.h)
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
        h.clock.advance(by: 1.d)
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        h.http.enqueue(.reply(Responses.ideas([Responses.idea("One")])))
        #expect(await h.service.runScheduledIdeasIfDue() == [h.path])
        await h.service.waitForRuns()
        #expect(try SupervisorStore(store: h.store).lastIdeasHead(projectPath: h.path) == ScheduledGit.head1)
    }

    /// An ideas run where HEAD cannot be read keeps its ideas and records no head.
    @Test func anIdeasRunWithoutAHeadKeepsItsIdeasAndRecordsNone() async throws {
        let git = SupervisorFakeGit { args in
            if args.contains("rev-parse"), args.contains("HEAD"), !args.contains("--abbrev-ref") {
                return ProcessResult(status: 128, stdout: Data(), stderr: Data("fatal\n".utf8))
            }
            return SupervisorFakeGit.standard(args)
        }
        let h = try ServiceHarness(git: git)
        defer { h.cleanup() }
        h.http.enqueue(.reply(Responses.ideas([Responses.idea("One")])))
        #expect(await h.service.handle(.requestIdeas(projectPath: h.path), client: nil) == [])
        await h.service.waitForRuns()
        #expect(try SupervisorStore(store: h.store).openIdeas(projectPath: h.path).map(\.title) == ["One"])
        #expect(try SupervisorStore(store: h.store).lastIdeasHead(projectPath: h.path) == nil)
    }

    @Test func anOnDemandRunRecordsItsHead() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        git.set(h.path, head: ScheduledGit.head2, committed: h.clock.now)
        h.http.enqueue(.reply(Responses.ideas([Responses.idea("One")])))
        #expect(await h.service.handle(.requestIdeas(projectPath: h.path), client: nil) == [])
        await h.service.waitForRuns()
        #expect(try SupervisorStore(store: h.store).lastIdeasHead(projectPath: h.path) == ScheduledGit.head2)
        // A day later, nothing new: no scheduled run.
        h.clock.advance(by: 25.h)
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
    }

    @Test func switchingOffStopsARunningScheduledRun() async throws {
        let git = ScheduledGit()
        let http = FakeHTTP([.reply(Responses.toolUse("list_dir", .object([:])))], hold: true)
        let h = try ServiceHarness(http: http, git: git.fake)
        defer { h.cleanup() }
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        #expect(await h.service.runScheduledIdeasIfDue() == [h.path])
        #expect(await eventually { http.held == 1 })
        await h.service.reconfigure(budget: SupervisorBudgetConfig(billingDay: 1, scheduledIdeas: false))
        http.release(10)
        await h.service.waitForRuns()
        #expect(http.requests.count == 1)
        let rows = try h.store.rawDatabase.query("SELECT status, error FROM supervisor_runs") { [try $0.text(0), try $0.optionalText(1) ?? ""] }
        #expect(rows == [["error", "scheduled ideas were switched off"]])
    }

    @Test func aStuckScheduledRunIsShownAndStartsNothing() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        // A scheduled row left `running` with no task behind it (its end could not be written).
        try h.store.rawDatabase.execute(
            "INSERT INTO supervisor_runs (id, project_path, kind, origin, model, started_at, status) VALUES (?, '/elsewhere', 'ideas', 'scheduled', 'm', ?, 'running')",
            [.text(UUID().uuidString), .real(h.clock.now.timeIntervalSince1970)])
        #expect(await h.service.runScheduledIdeasIfDue().isEmpty)
        #expect(await h.service.budgetSnapshot().reason == SupervisorService.stuckScheduledReason)
        // Switched off, it no longer matters.
        await h.service.reconfigure(budget: SupervisorBudgetConfig(billingDay: 1, scheduledIdeas: false))
        #expect(await h.service.budgetSnapshot().reason == nil)
    }

    @Test func aRunningScheduledRunIsNotStuck() async throws {
        let git = ScheduledGit()
        let http = FakeHTTP(hold: true)
        let h = try ServiceHarness(http: http, git: git.fake)
        defer { h.cleanup() }
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now)
        #expect(await h.service.runScheduledIdeasIfDue() == [h.path])
        #expect(await h.service.budgetSnapshot().reason == nil)
        http.release(10)
        await h.service.waitForRuns()
    }

    @Test func aBogusFutureSessionDoesNotHideARealCommit() async throws {
        let git = ScheduledGit()
        let h = try ServiceHarness(git: git.fake)
        defer { h.cleanup() }
        git.set(h.path, head: ScheduledGit.head1, committed: h.clock.now.addingTimeInterval(-1.d))
        try h.store.upsert(SessionInfo(
            id: "s-f", name: "f", projectPath: h.path, status: .idle, lastActivity: h.clock.now.addingTimeInterval(30.d), task: nil))
        #expect(await h.service.runScheduledIdeasIfDue() == [h.path])
        await h.service.waitForRuns()
    }
}

/// A git answering the one probe of scheduled ideas (`log -n 1 --format=%H %ct`) per project,
/// and the context gatherer's calls as `SupervisorFakeGit.standard` does.
final class ScheduledGit: Sendable {
    static let head1 = String(repeating: "1a", count: 20)
    static let head2 = String(repeating: "2b", count: 20)

    private let answers = Mutex<[String: String]>([:])
    private let probeCount = Mutex(0)

    func set(_ path: String, head: String, committed: Date) {
        setRaw(path, "\(head) \(Int(committed.timeIntervalSince1970))")
    }

    func setRaw(_ path: String, _ output: String) {
        answers.withLock { $0[path] = output }
    }

    /// Git fails for the project (as it does where there is no repository).
    func fail(_ path: String) {
        answers.withLock { $0[path] = nil }
    }

    var probes: Int { probeCount.withLock { $0 } }

    var fake: SupervisorFakeGit {
        SupervisorFakeGit { [self] args in
            let answer = answers.withLock { answers in
                answers.first { entry in args.contains { $0 == entry.key || $0.hasSuffix("=" + entry.key) } }?.value
            }
            // The gatherer's HEAD (what an ideas run records) is the project's own.
            if args.contains("rev-parse"), args.contains("HEAD"), !args.contains("--abbrev-ref"), let head = answer?.split(separator: " ").first {
                return ProcessResult(status: 0, stdout: Data((head + "\n").utf8), stderr: Data())
            }
            guard args.contains("--format=%H %ct") else { return SupervisorFakeGit.standard(args) }
            probeCount.withLock { $0 += 1 }
            guard let output = answer else {
                return ProcessResult(status: 128, stdout: Data(), stderr: Data("fatal\n".utf8))
            }
            return ProcessResult(status: 0, stdout: Data((output + "\n").utf8), stderr: Data())
        }
    }
}

extension ServiceHarness {
    /// Records `usd` as spent by a scheduled run started at `date`.
    func prefillScheduled(_ usd: Double, at date: Date) throws {
        try store.rawDatabase.execute(
            "INSERT INTO supervisor_runs (id, project_path, kind, origin, model, started_at, status, charged_usd) VALUES (?, ?, 'summary', 'scheduled', 'm', ?, 'ok', ?)",
            [.text(UUID().uuidString), .text("/elsewhere"), .real(date.timeIntervalSince1970), .real(usd)])
    }
}

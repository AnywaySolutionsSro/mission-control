import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// The supervisor's initiative loop: checks at quiet moments, the feeds, and their pushes.
@Suite struct SupervisorInitiativeTests {
    static let quiet = SupervisorAppAccess.quietForTests(true)

    /// A service on the harness's store with `checks` and an app access that says whether the
    /// Studio is quiet. Its loop sleeps through `sleep` (by default: until cancelled).
    func service(
        _ h: ServiceHarness, checks: [any InitiativeCheck], app: SupervisorAppAccess = quiet,
        projects: [ProjectInfo]? = nil, keys: FakeKeys? = nil,
        sleep: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(3600)) }
    ) -> SupervisorService {
        let clock = h.clock
        let logs = h.logs
        let listed = projects ?? [h.project.info]
        return SupervisorService(
            store: h.store, keys: keys ?? h.keys, budget: SupervisorBudgetConfig(billingDay: 1), projects: { listed },
            timeline: { _ in [] }, app: app, runner: h.git, git: .fake, http: h.http, clock: { clock.now }, calendar: TestCalendar.utc,
            log: { line in logs.withLock { $0.append(line) } },
            initiative: InitiativeSetup(checks: checks, runner: CheckRunner(""), tools: InitiativeFixtures.none, sleep: sleep))
    }

    static func idea(_ title: String, project: String, status: SupervisorIdea.Status = .new, at seconds: TimeInterval = 0) -> SupervisorIdea {
        SupervisorIdea(
            id: UUID(), projectPath: project, kind: .idea, title: title, rationale: "Because\u{202E} the parser has no tests.",
            proposedPrompt: nil, businessLogic: false, status: status, createdAt: Date(timeIntervalSince1970: 1_800_000_000 + seconds))
    }

    func insert(_ ideas: [SupervisorIdea], into h: ServiceHarness) throws {
        let ledger = SupervisorStore(store: h.store)
        let run = UUID()
        try ledger.begin(SupervisorStore.Run(
            id: run, projectPath: ideas[0].projectPath, kind: .ideas, origin: .onDemand, startedAt: h.clock.now))
        for idea in ideas { try ledger.insert(idea, runId: run) }
    }

    /// Waits until everything sent to `recorder` before this call has been received.
    static func flush(_ recorder: OutboxRecorder) async {
        let marker = ServerMessage.error("flush-\(UUID().uuidString)")
        _ = recorder.outbox.send(marker)
        _ = await recorder.waitFor { $0.contains(marker) }
    }

    @Test func checksNeedNoAPIKeyAndSpendNothing() async throws {
        let h = try ServiceHarness(keys: FakeKeys(nil))
        defer { h.cleanup() }
        let brew = ScriptedCheck("brew", .facts([InitiativeFacts.formula("ripgrep")], skipped: 0))
        let service = service(h, checks: [brew], keys: FakeKeys(nil))
        await service.initiativeTick()
        #expect(await service.suggestions(projectPath: nil).items.map(\.id) == ["brewFormula:ripgrep"])
        #expect(h.http.requests.isEmpty)
        #expect(await service.budgetSnapshot().spentUSD == 0)
    }

    @Test func oneDueCheckRunsPerTickAndOnlyWhenQuiet() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        let quiet = Mutex(false)
        var app = SupervisorAppAccess()
        app.quiet = { quiet.withLock { $0 } }
        let a = ScriptedCheck("a", .facts([], skipped: 0))
        let b = ScriptedCheck("b", kinds: [.npmGlobal], .facts([], skipped: 0))
        let service = service(h, checks: [a, b], app: app)
        await service.initiativeTick()
        #expect(a.runs + b.runs == 0)
        quiet.withLock { $0 = true }
        await service.initiativeTick()
        #expect(a.runs + b.runs == 1)
        await service.initiativeTick()
        #expect((a.runs, b.runs) == (1, 1))
    }

    @Test func diskPressureIsCheckedEvenWhenBusy() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        let disk = DiskPressureInitiative(volume: { (total: 1_000_000_000_000, free: 1_000_000_000) })
        let service = service(h, checks: [ScriptedCheck("brew", .facts([], skipped: 0)), disk], app: SupervisorAppAccess())
        await service.initiativeTick()
        #expect(await service.suggestions(projectPath: nil).items.map(\.id) == ["diskPressure:home"])
    }

    @Test func aFailedCheckKeepsTheOldItemsAndLogsOnce() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        let brew = ScriptedCheck("brew", .facts([InitiativeFacts.formula("ripgrep")], skipped: 0))
        let service = service(h, checks: [brew])
        await service.initiativeTick()
        brew.then(.failed("brew exited with status 1"))
        h.clock.advance(by: 3600)
        await service.initiativeTick()
        h.clock.advance(by: 3600)
        await service.initiativeTick()
        #expect(await service.suggestions(projectPath: nil).items.map(\.id) == ["brewFormula:ripgrep"])
        #expect(h.logs.withLock { $0 } == ["initiative: brew failed: brew exited with status 1"])
        #expect(brew.runs == 2)
    }

    @Test func subscribersOfAProjectGetItsFeedWhenItChanges() async throws {
        let other = try TempProject(name: "other")
        defer { other.cleanup() }
        let h = try ServiceHarness()
        defer { h.cleanup() }
        let env = ScriptedCheck(
            "env", kinds: [.environment], .facts([InitiativeFacts.environment("post-tool", projectPath: h.path)], skipped: 0))
        let service = service(h, checks: [env], projects: [h.project.info, other.info])
        let mine = OutboxRecorder()
        let theirs = OutboxRecorder()
        defer { mine.stop(); theirs.stop() }
        let opened = await service.handle(.openProject(projectPath: h.path), client: mine.outbox)
        #expect(opened.first?.projectStateValue?.suggestions == [])
        _ = await service.handle(.openProject(projectPath: other.root.path), client: theirs.outbox)
        await service.initiativeTick()
        #expect(await mine.waitFor { $0.contains { $0.projectStateValue?.suggestions.map(\.id) == ["environment:post-tool"] } })
        // Nothing changed: no second push. The other project's subscriber gets nothing.
        h.clock.advance(by: 60)
        await service.initiativeTick()
        // Pushes reach the outbox during the tick: a marker sent after it arrives after them.
        await Self.flush(mine)
        await Self.flush(theirs)
        #expect(mine.messages.compactMap(\.projectStateValue).count == 1)
        #expect(theirs.messages.compactMap(\.projectStateValue).isEmpty)
        // A dismissal through the store is a change the next tick pushes.
        _ = try SuggestionStore(store: h.store).dismiss("environment:post-tool")
        await service.initiativeTick()
        #expect(await mine.waitFor { $0.compactMap(\.projectStateValue).last?.suggestions == [] })
        // A client that left is no longer sent anything.
        await service.clientGone(mine.outbox.id)
        await service.initiativeTick()
        #expect(await service.sentFeedCount == 1)
        await service.clientGone(theirs.outbox.id)
        await service.initiativeTick()
        #expect(await service.sentFeedCount == 0)
    }

    @Test func newIdeasShowInTheProjectFeed() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        let fresh = Self.idea("\u{1B}[31mAdd parser tests\u{1B}[0m\u{200B}", project: h.path, at: 10)
        let older = Self.idea("Split the module", project: h.path)
        let elsewhere = Self.idea("Elsewhere", project: "/somewhere/else", at: 5)
        try insert([fresh, older, Self.idea("Accepted", project: h.path, status: .accepted),
                    Self.idea("Dismissed", project: h.path, status: .dismissed)], into: h)
        try insert([elsewhere], into: h)
        let service = service(h, checks: [])
        let feed = await service.suggestions(projectPath: h.path)
        #expect(feed.more == 0)
        #expect(feed.items.map(\.title) == ["Split the module", "Add parser tests"])
        let first = try #require(feed.items.last)
        #expect(first == Suggestion(
            id: "idea:\(fresh.id.uuidString)", kind: .idea, subject: fresh.id.uuidString, projectPath: h.path,
            title: "Add parser tests", detail: "Because the parser has no tests.", urgency: .info, facts: fresh.id.uuidString,
            action: .openIdea(fresh.id), firstSeen: fresh.createdAt))
        #expect(try await service.state(ofForTests: h.path).suggestions.map(\.title) == ["Split the module", "Add parser tests"])
        // Home's feed holds every project's new ideas.
        #expect(await service.suggestions(projectPath: nil).items.map(\.title) == ["Split the module", "Elsewhere", "Add parser tests"])
        // A muted idea, or every idea muted, is not shown.
        let store = SuggestionStore(store: h.store)
        try store.mute(kind: .idea, subject: older.id.uuidString)
        #expect(await service.suggestions(projectPath: h.path).items.map(\.title) == ["Add parser tests"])
        try store.mute(kind: .idea, subject: nil)
        #expect(await service.suggestions(projectPath: nil).items.isEmpty)
    }

    @Test func theFeedKeepsFiftyAndCountsTheRestAcrossChecksAndIdeas() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        let facts = (0..<60).map { InitiativeFacts.formula("pkg\($0)", projectPath: h.path) }
        try insert((0..<5).map { Self.idea("Idea \($0)", project: h.path, at: -Double($0 + 1)) }, into: h)
        let urgent = InitiativeFacts.formula("urgent", urgency: .urgent, projectPath: h.path)
        let service = service(h, checks: [ScriptedCheck("brew", .facts(facts + [urgent], skipped: 0))])
        await service.initiativeTick()
        let feed = await service.suggestions(projectPath: h.path)
        #expect(feed.items.count == SuggestionStore.maxShown)
        #expect(feed.more == 61 + 5 - SuggestionStore.maxShown)
        #expect(feed.items.first?.id == "brewFormula:urgent")
        // The ideas were made before the check first saw the packages: they come right after the urgent one.
        #expect(feed.items.dropFirst().prefix(5).allSatisfy { $0.kind == .idea })
    }

    @Test func theChecksNeverRunConcurrently() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        let gate = CheckGate()
        // Due at the same time, ties go by id: "a-slow" runs first.
        let slow = ScriptedCheck("a-slow", gate: gate, .facts([], skipped: 0))
        let next = ScriptedCheck("b-next", kinds: [.npmGlobal], .facts([], skipped: 0))
        let service = service(h, checks: [slow, next])
        async let first: Void = service.initiativeTick()
        #expect(await eventually { slow.runs == 1 })
        // A tick while the first is still running does nothing at all.
        await service.initiativeTick()
        #expect((slow.runs, next.runs) == (1, 0))
        gate.release()
        await first
        #expect(slow.maxInFlight == 1)
        await service.initiativeTick()
        #expect((slow.runs, next.runs) == (1, 1))
    }

    @Test func theLoopTicksAfterEachSleepAndStopsWithTheService() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        let sleeps = Mutex(0)
        let brew = ScriptedCheck("brew", .facts([InitiativeFacts.formula("ripgrep")], skipped: 0))
        var running: SupervisorService? = service(h, checks: [brew], sleep: {
            let count = sleeps.withLock { $0 += 1; return $0 }
            if count > 1 { try? await Task.sleep(for: .seconds(3600)) }
        })
        #expect(await eventually { brew.runs == 1 })
        #expect(await eventually { sleeps.withLock { $0 } == 2 })
        let loop = try #require(running?.initiativeLoop)
        running = nil
        await loop.ended()
        #expect(sleeps.withLock { $0 } == 2)
        #expect(brew.runs == 1)
    }

    @Test func stoppingTheInitiativeEndsTheLoop() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        let brew = ScriptedCheck("brew", .facts([], skipped: 0))
        let service = service(h, checks: [brew])
        service.stopInitiative()
        await service.initiativeLoop.ended()
        #expect(brew.runs == 0)
    }

    @Test func heavyWorkMakesTheStudioBusy() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        var app = Self.quiet
        app.heavyWork = { true }
        let brew = ScriptedCheck("brew", .facts([], skipped: 0))
        let service = service(h, checks: [brew], app: app)
        await service.initiativeTick()
        #expect(brew.runs == 0)
    }

    @Test func theAppsSetupRunsInAPrivateFolderOrNotAtAll() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        let folder = h.project.root.appendingPathComponent("initiative")
        let setup = try #require(InitiativeSetup.standard(app: SupervisorAppAccess(), folder: folder, log: { _ in }))
        #expect(setup.checks.map(\.id) == ["brew", "npm", "pnpm", "pip", "macOS", "disk", "cleanup", "agents", "environment"])
        var info = stat()
        #expect(lstat(folder.path, &info) == 0 && info.st_mode & 0o777 == 0o700)
        let file = h.project.root.appendingPathComponent("a-file")
        try Data().write(to: file)
        #expect(InitiativeSetup.standard(app: SupervisorAppAccess(), folder: file, log: { line in h.logs.withLock { $0.append(line) } }) == nil)
        #expect(h.logs.withLock { $0 }.contains { $0.hasPrefix("initiative: the checks' folder cannot be used") })
        // The public init starts the app's loop only with a folder; its first tick is minutes away.
        let app = SupervisorService(
            store: h.store, keys: h.keys, budget: SupervisorBudgetConfig(billingDay: 1), projects: { [] }, git: .fake, initiativeFolder: folder)
        #expect(await app.hasChecks)
        app.stopInitiative()
        await app.initiativeLoop.ended()
        let none = SupervisorService(store: h.store, keys: h.keys, budget: SupervisorBudgetConfig(billingDay: 1), projects: { [] }, git: .fake)
        #expect(await !none.hasChecks)
    }

    @Test func ideasBeyondTheFeedAreCounted() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        try insert((0..<55).map { Self.idea("Idea \($0)", project: h.path, at: Double($0)) }, into: h)
        let service = service(h, checks: [])
        let project = await service.suggestions(projectPath: h.path)
        #expect(project.items.count == 50 && project.more == 5)
        let all = await service.suggestions(projectPath: nil)
        #expect(all.items.count == 50 && all.more == 5)
        // The newest 50 are the ones read; shown oldest first.
        #expect(all.items.first?.title == "Idea 5")
    }

    @Test func runsArePersistedAcrossRestartsAndBadRowsIgnored() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        let brew = ScriptedCheck("brew", interval: 86_400, .facts([], skipped: 0))
        await service(h, checks: [brew]).initiativeTick()
        #expect(brew.runs == 1)
        try h.store.withDatabase { db in
            try db.execute("INSERT INTO supervisor_initiative_runs (id, at, failed) VALUES ('npm', ?, 0)", [.real(.infinity)])
            try db.execute("INSERT INTO supervisor_initiative_runs (id, at, failed) VALUES ('removed', 0, 0)")
        }
        h.clock.advance(by: 3600)
        let npm = ScriptedCheck("npm", kinds: [.npmGlobal], interval: 86_400, .facts([], skipped: 0))
        let restarted = service(h, checks: [brew, npm])
        await restarted.initiativeTick()
        await restarted.initiativeTick()
        #expect(brew.runs == 1)
        #expect(npm.runs == 1)
        // A check that no longer exists is forgotten when the runs are saved.
        let ids = try h.store.withDatabase { db in try db.query("SELECT id FROM supervisor_initiative_runs ORDER BY id") { try $0.text(0) } }
        #expect(ids == ["brew", "npm"])
    }

    @Test func anUnreadableRunTableIsLoggedAndTheChecksStillRun() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        try h.store.withDatabase { db in
            try db.execute("CREATE TABLE supervisor_initiative_runs (other TEXT)")
        }
        let brew = ScriptedCheck("brew", .facts([], skipped: 0))
        let service = service(h, checks: [brew])
        await service.initiativeTick()
        #expect(brew.runs == 1)
        #expect(h.logs.withLock { $0 }.filter { $0.hasPrefix("initiative: ") }.count == 2)
    }

    @Test func aProjectThreadsListSuggestionsReadsItsProjectsFeed() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        let store = SuggestionStore(store: h.store)
        try store.replace(kind: .environment, with: [InitiativeFacts.environment("post-tool", projectPath: h.path)], now: h.clock.now)
        try store.replace(kind: .brewFormula, with: [InitiativeFacts.formula("machine-wide")], now: h.clock.now)
        let use: JSONValue = .object([
            "type": .string("tool_use"), "id": .string("toolu_1"), "name": .string(SuggestionTools.listSuggestions),
            "input": .object([:]),
        ])
        h.http.enqueue(.reply(Responses.message([use], stop: "tool_use")), .reply(Responses.text("Two things.")))
        #expect(await h.service.handle(.sendThreadMessage(projectPath: h.path, text: "What needs me?", ideaId: nil), client: nil) == [])
        await h.service.waitForRuns()
        let second = try #require(h.http.requests.dropFirst().first?.text)
        #expect(second.contains("soon · environment · Hook post-tool has no file"))
        #expect(!second.contains("machine-wide"))
    }

    @Test func aServiceWithoutChecksStillReadsTheFeed() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        try SuggestionStore(store: h.store).replace(kind: .brewFormula, with: [InitiativeFacts.formula("ripgrep")], now: h.clock.now)
        await h.service.initiativeTick()
        #expect(await h.service.suggestions(projectPath: nil).items.map(\.id) == ["brewFormula:ripgrep"])
    }

    @Test func anUnreadableFeedIsEmptyAndLogged() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        try insert([Self.idea("Kept out", project: h.path)], into: h)
        try h.store.withDatabase { db in
            try db.execute("DROP TABLE supervisor_suggestion_mutes")
            try db.execute("DROP TABLE supervisor_suggestions")
        }
        #expect(await h.service.suggestions(projectPath: h.path).items.isEmpty)
        #expect(await h.service.suggestions(projectPath: nil).items.isEmpty)
        #expect(h.logs.withLock { $0 }.contains { $0.hasPrefix("supervisor: cannot read the suggestions") })
    }

    @Test func aProjectStateFromAnOlderHostHasNoSuggestions() throws {
        let state = ProjectSupervisorState(projectPath: "/p", summary: nil, ideas: [], thread: [], busy: false)
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
        #expect(json["suggestions"] is [Any])
        json["suggestions"] = nil
        let old = try JSONDecoder().decode(ProjectSupervisorState.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.suggestions == [])
        json["suggestions"] = ["not a suggestion", ["id": 3]]
        #expect(try JSONDecoder().decode(ProjectSupervisorState.self, from: JSONSerialization.data(withJSONObject: json)).suggestions == [])
        json["suggestions"] = "not a list"
        #expect(try JSONDecoder().decode(ProjectSupervisorState.self, from: JSONSerialization.data(withJSONObject: json)).suggestions == [])
        let many = (0..<80).map { n in
            Suggestion(id: "idea:\(n)", kind: .idea, subject: "\(n)", projectPath: "/p", title: "t", detail: "d", urgency: .info,
                       facts: "f", action: .none, firstSeen: Date(timeIntervalSince1970: 0))
        }
        let full = ProjectSupervisorState(projectPath: "/p", summary: nil, ideas: [], thread: [], busy: false, suggestions: many)
        #expect(full.suggestions.count == ProjectSupervisorState.maxSuggestions)
        let decoded = try JSONDecoder().decode(ProjectSupervisorState.self, from: JSONEncoder().encode(
            ProjectSupervisorState(projectPath: "/p", summary: nil, ideas: [], thread: [], busy: false, suggestions: Array(many.prefix(2)))))
        #expect(decoded.suggestions == Array(many.prefix(2)))
    }
}

/// What the engine tells the loop: whether the Studio is quiet, its free space, the last scan.
@Suite struct SupervisorInitiativeEngineTests {
    @Test func theEngineSaysQuietOnlyWithNoSessionWorkingALowLoadAndACalmMachine() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        let load = Mutex(0.1)
        let calm = Mutex(true)
        await h.engine.useHousekeeping(
            probe: LoadProbe(loadPerCore: { load.withLock { $0 } }, thermalIsCalm: { calm.withLock { $0 } }),
            volume: { _ in (total: 100, free: 7) })
        let engine = h.engine
        let app = SupervisorAppAccess.reading({ engine }, studio: .none)
        #expect(await app.quiet())
        #expect(await !app.heavyWork())
        load.withLock { $0 = 0.7 }
        #expect(await !app.quiet())
        load.withLock { $0 = .nan }
        #expect(await !app.quiet())
        load.withLock { $0 = 0.1 }
        calm.withLock { $0 = false }
        #expect(await !app.quiet())
        calm.withLock { $0 = true }
        try h.store.upsert(SessionInfo(
            id: "s-1", name: "s-1", projectPath: h.projectPath, status: .working, lastActivity: h.clock.now, task: nil, agent: .claude))
        #expect(await !app.quiet())
        // Without housekeeping's home there is no volume to measure, and no scan yet.
        #expect(await app.volume() == nil)
        #expect(await app.housekeepingReport() == nil)
        await h.engine.useHousekeeping(home: h.base.path, scratchRoot: h.base.path + "/scratch") { _ in nil }
        #expect(await app.volume().map { [$0.total, $0.free] } == [100, 7])
        // An engine that is gone reads as busy, with nothing to measure.
        let gone = SupervisorAppAccess.reading({ nil }, studio: .none)
        #expect(await !gone.quiet())
        #expect(await !gone.heavyWork())
        #expect(await !SupervisorAppAccess().heavyWork())
        #expect(await gone.volume() == nil)
        #expect(await gone.housekeepingReport() == nil)
        #expect(await !SupervisorAppAccess().quiet())
        #expect(await SupervisorAppAccess().volume() == nil)
        #expect(await SupervisorAppAccess().housekeepingReport() == nil)
    }
}

extension SupervisorAppAccess {
    static func quietForTests(_ quiet: Bool) -> SupervisorAppAccess {
        var access = SupervisorAppAccess()
        access.quiet = { quiet }
        return access
    }
}

extension SupervisorService {
    /// `state(of:)`, for a test outside the actor.
    func state(ofForTests path: String) throws -> ProjectSupervisorState {
        try state(of: path)
    }
}

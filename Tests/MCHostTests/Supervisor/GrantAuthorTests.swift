import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// ZF2 (Z3 I2): text a standing grant sends to a session is the Supervisor's in the session's
/// conversation, never the user's: its item carries `author`, live and after a restart.
@Suite(.timeLimit(.minutes(1))) struct GrantAuthorTests {
    static func user(_ id: String, _ text: String = "Carry on", author: MessageAuthor? = nil) -> TimelineItem {
        TimelineItem(id: id, at: Date(timeIntervalSince1970: 1), kind: .userMessage(text: text), author: author)
    }

    @Test func aMarkedMessageArrivesAsTheSupervisorsAndNoAgentCanMarkOne() async {
        let timeline = TimelineService(log: { _ in })
        await timeline.markAuthor(.supervisor, sessionId: "s", itemIds: ["m-1"])
        // The agent's echo carries no author; a driver's item that claims one is cleaned.
        await timeline.ingest(sessionId: "s", items: [
            Self.user("m-1"), Self.user("m-2", author: .supervisor),
            TimelineItem(id: "m-1x", at: Date(), kind: .assistantText(text: "ok"), author: .supervisor),
        ], reset: false)
        #expect(await timeline.heldItems("s")?.map(\.author) == [.supervisor, nil, nil])
        // A message stored before its mark (an echo that came first) is marked and sent again.
        await timeline.ingest(sessionId: "s", items: [Self.user("m-3")], reset: false)
        await timeline.markAuthor(.supervisor, sessionId: "s", itemIds: ["m-3", "absent"])
        #expect(await timeline.heldItems("s")?.last?.author == .supervisor)
        // Marking again changes nothing; a seeded history keeps the marks.
        await timeline.markAuthor(.supervisor, sessionId: "s", itemIds: ["m-3"])
        await timeline.seed(sessionId: "s", history: [Self.user("m-1"), Self.user("m-0")])
        #expect(await timeline.heldItems("s")?.map(\.author) == [.supervisor, nil])
    }

    /// Kept while the session is, read back as many as its timeline keeps, and gone with it.
    @Test func theMarksLiveAsLongAsTheirSession() throws {
        let store = try Store(path: ":memory:")
        let marks = TimelineAuthorStore(store: store)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(try marks.marks(sessionId: "s").isEmpty)
        try marks.mark(.supervisor, sessionId: "s", itemId: "old", at: now)
        try store.rawDatabase.execute(
            """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < ?)
            INSERT INTO timeline_authors SELECT 's', 'm-' || i, 'supervisor', ? + i FROM n
            """, [.int(Int64(TimelineService.maxAuthorMarks)), .real(now.timeIntervalSince1970)])
        let kept = try marks.marks(sessionId: "s")
        #expect(kept.count == TimelineService.maxAuthorMarks && TimelineService.maxAuthorMarks == TimelineService.Settings().maxItems)
        #expect(kept.last?.itemId == "m-\(TimelineService.maxAuthorMarks)" && !kept.contains { $0.itemId == "old" })
        // Years later a mark is still there: only the session's removal takes it.
        try marks.mark(.supervisor, sessionId: "t", itemId: "first", at: now)
        try marks.mark(.supervisor, sessionId: "t", itemId: "new", at: now.addingTimeInterval(10 * 365 * 24 * 3_600))
        #expect(try marks.marks(sessionId: "t").map(\.itemId) == ["first", "new"])
        try store.upsert(SessionInfo(id: "t", name: "t", projectPath: "/p", status: .idle, lastActivity: now, task: nil))
        try store.removeSession(id: "t")
        #expect(try marks.marks(sessionId: "t").isEmpty && marks.marks(sessionId: "s").count == TimelineService.maxAuthorMarks)
        // An author this version does not know reads as not the user's.
        try store.rawDatabase.execute("INSERT INTO timeline_authors VALUES ('u', 'x', 'robot', 1)")
        #expect(try marks.marks(sessionId: "u").map(\.author) == [.unknown])
    }

    /// The engine with a timeline: the grant's first prompt and its messages are marked, in the
    /// store and in the timeline; a mark that cannot be stored refuses the message.
    @Test func theEngineMarksWhatAGrantSends() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let timeline = TimelineService(log: { _ in })
        let (engine, supervisor) = try Self.grantEngine(harness, timeline: timeline)
        let sessions = try #require(GrantDraft(scope: SupervisorGrantServiceTests.sessions, projectPath: harness.projectPath, durationSeconds: 3_600))
        #expect(await engine.handle(.giveGrant(draft: sessions)) == [])
        let messages = try #require(GrantDraft(scope: .messageOwnSessions(maxPerHour: 4), projectPath: harness.projectPath, durationSeconds: 3_600))
        #expect(await engine.handle(.giveGrant(draft: messages)) == [])
        let brief = SessionBrief(title: "One", prompt: "Do it", workflow: .implement, agent: .claude, model: nil, effort: nil,
                                 mode: .rules, isolation: .sameCheckout, stepId: nil)!
        let message = ThreadMessage(id: UUID(), projectPath: harness.projectPath, role: .supervisor, body: "x",
                                    at: harness.clock.now, ideaId: nil, action: .startBrief(brief))
        try SupervisorStore(store: harness.store).insert(message, runId: nil)
        await supervisor.recordProposal(of: message, thread: harness.projectPath)
        await supervisor.waitForGrants()
        let session = try #require(try harness.store.sessions().first)
        let marks = TimelineAuthorStore(store: harness.store)
        #expect(try marks.marks(sessionId: session.id).count == 1)
        // A message to the idle session: marked before it is sent.
        try harness.store.upsert(session.with(status: .idle, lastActivity: harness.clock.now))
        let grant = try #require(try GrantStore(store: harness.store).live(now: harness.clock.now).first { $0.scope.kind == .messageOwnSessions }).id
        let sent = await engine.performGranted(.sendText(sessionId: session.id, text: "Carry on"), grant: grant)
        #expect(!sent.contains(where: HostEngine.isRefusal))
        let ids = try marks.marks(sessionId: session.id).map(\.itemId)
        #expect(ids.count == 2)
        await timeline.ingest(sessionId: session.id, items: ids.map { Self.user($0) }, reset: false)
        #expect(await timeline.heldItems(session.id)?.filter { ids.contains($0.id) }.allSatisfy { $0.author == .supervisor } == true)
        // After a restart: the marks come back before the history is seeded.
        let fresh = TimelineService(log: { _ in })
        let (again, _) = try Self.grantEngine(harness, timeline: fresh)
        await again.restoreAuthors(of: session.id)
        await fresh.seed(sessionId: session.id, history: ids.map { Self.user($0) } + [Self.user("mine")])
        #expect(await fresh.heldItems(session.id)?.map(\.author) == [.supervisor, .supervisor, nil])
        // The store cannot keep the mark: the message is refused, unsent.
        try harness.store.upsert(session.with(status: .idle, lastActivity: harness.clock.now))
        try harness.store.rawDatabase.execute("DROP TABLE timeline_authors")
        try harness.store.rawDatabase.execute("CREATE TABLE timeline_authors (x TEXT)")
        #expect(await engine.performGranted(.sendText(sessionId: session.id, text: "Again"), grant: grant)
            == [.error(HostErrorText.storeFailure)])
        await again.restoreAuthors(of: session.id)
    }

    /// A session the user started from a goal's brief card is the Supervisor's ("by
    /// Supervisor") once a goal grant sends it a message, and that message is marked.
    @Test func aGoalGrantsMessageMakesTheUsersBriefSessionTheSupervisors() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let timeline = TimelineService(log: { _ in })
        let (engine, supervisor) = try Self.grantEngine(harness, timeline: timeline)
        let plan = try BoardStore(store: harness.store).save(
            PlanDraft(goalId: nil, goalTitle: "Ship", projectPath: harness.projectPath,
                      steps: [DraftStep(title: "One", workflow: .implement)], baseRevision: nil),
            id: UUID(), at: harness.clock.now)
        let brief = SessionBrief(title: "One", prompt: "Do it", workflow: .implement, agent: .claude, model: nil, effort: nil,
                                 mode: .rules, isolation: .sameCheckout, stepId: plan.steps[0].id)!
        func propose(_ action: ThreadAction) async throws -> ThreadMessage {
            let message = ThreadMessage(id: UUID(), projectPath: harness.projectPath, role: .supervisor, body: "x",
                                        at: harness.clock.now, ideaId: nil, action: action)
            try SupervisorStore(store: harness.store).insert(message, runId: nil)
            await supervisor.recordProposal(of: message, thread: harness.projectPath)
            await supervisor.waitForGrants()
            return message
        }
        let card = try await propose(.startBrief(brief))
        let record = try #require(try ProposalStore(store: harness.store).records(messages: [card.id]).first)
        // The user's click starts it.
        #expect(await engine.handle(.startSession(
            projectPath: harness.projectPath, prompt: "Do it", permissionMode: .rules, agent: .claude,
            origin: StartOrigin(proposal: record.proposal.id, brief: 0))).isStarted)
        let session = try #require(try harness.store.sessions().first)
        #expect(await supervisor.grantsState().sessions.isEmpty)
        let grant = try #require(GrantDraft(
            scope: .messageOwnSessions(maxPerHour: 4), projectPath: harness.projectPath, goalId: plan.goal.id, durationSeconds: 3_600))
        #expect(await engine.handle(.giveGrant(draft: grant)) == [])
        try harness.store.upsert(session.with(status: .idle, lastActivity: harness.clock.now))
        _ = try await propose(.replyToSession(sessionId: session.id, text: "Carry on"))
        let state = await supervisor.grantsState()
        #expect(state.sessions == [session.id] && state.starts.isEmpty)
        #expect(try TimelineAuthorStore(store: harness.store).marks(sessionId: session.id).count == 1)
    }

    static func grantEngine(_ harness: EngineHarness, timeline: TimelineService) throws -> (HostEngine, SupervisorService) {
        let project = ProjectInfo(name: "demo", path: harness.projectPath)
        let link = SupervisorLogs.Box<HostEngine?>(nil)
        let supervisor = SupervisorService(
            store: harness.store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1, grantsEnabled: true),
            projects: { [project] }, timeline: { _ in [] }, runner: SupervisorFakeGit(), git: .fake, http: FakeHTTP(),
            clock: { harness.clock.now }, calendar: TestCalendar.utc, log: { _ in },
            grants: .engine { link.withLock { $0 } })
        let (runtime, _) = ScriptedRuntime.runtime(scripts: DriveScripts.idle, clock: { Date() }, drivers: DriveScripts.drivers)
        let engine = HostEngine(
            store: harness.store, rules: RuleEngine(home: HostEngine.noHome),
            tmux: TmuxController(runner: harness.runner, tmux: URL(fileURLWithPath: "/opt/homebrew/bin/tmux"), server: "mc-fake"),
            notifier: nil, paths: harness.paths, config: harness.config,
            clock: { harness.clock.now }, timeline: timeline, supervisor: supervisor, gitTools: .none, hookProcesses: FakeHookProcesses(),
            git: .none(hostRoot: harness.paths.root), review: ChangeReview.none,
            runtime: runtime,
            agentEnvironment: { ["HOME": harness.base.appendingPathComponent("home").path] }, orphanProbe: DriveScripts.probe)
        link.withLock { $0 = engine }
        return (engine, supervisor)
    }
}

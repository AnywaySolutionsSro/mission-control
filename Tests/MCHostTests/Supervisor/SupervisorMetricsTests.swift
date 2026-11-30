import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A service over an in-memory store whose records, feed, board, sessions and review times the
/// test writes, with a clock it moves.
struct MetricsRig {
    let service: SupervisorService
    let store: Store
    let project: TempProject
    let clock = TestDate()
    let logs = SupervisorLogs()
    let reviewed = SupervisorLogs.Box<[String: Date]>([:])
    let http = FakeHTTP()

    init() throws {
        project = try TempProject()
        store = try Store(path: ":memory:")
        var app = SupervisorAppAccess()
        let (reviewed, clock, logs, listed) = (reviewed, clock, logs, [project.info])
        app.reviewOpenedAt = { id in reviewed.withLock { $0[id] } }
        service = SupervisorService(
            store: store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1), projects: { listed },
            timeline: { _ in [] }, app: app, runner: SupervisorFakeGit(), git: .fake, http: http, clock: { clock.now },
            calendar: TestCalendar.utc, log: { line in logs.withLock { $0.append(line) } })
    }

    var path: String { project.root.path }

    static func brief(_ prompt: String = "Do the step") -> ThreadAction {
        .startBrief(SessionBrief(title: "Step", prompt: prompt, workflow: .implement, agent: .claude, model: nil, effort: nil,
                                 mode: .plan, isolation: .worktree, stepId: nil)!)
    }

    static let retire = ThreadAction.retireNote(noteId: UUID(), reason: "stale", replacement: nil)
    static let note = ThreadAction.saveNote(projectPath: "/p", text: "We ship on Fridays", kind: .fact, reason: nil, scope: nil)

    /// A proposal of `action` shown `daysAgo` days ago, then settled to `state`.
    func proposal(_ action: ThreadAction, _ state: SupervisorProposal.State, daysAgo: Double = 1) throws {
        let at = clock.now.addingTimeInterval(-daysAgo * 86_400)
        let id = UUID()
        let proposals = ProposalStore(store: store)
        try proposals.insert(SupervisorProposal(id: id, messageId: UUID(), action: action, state: .open), thread: path, at: at)
        guard state != .open else { return }
        _ = try proposals.settle(id, to: state, doneBy: state == .done ? .user : nil, at: at)
    }

    func proposals(_ action: ThreadAction, done: Int, dismissed: Int = 0, open: Int = 0, stale: Int = 0, daysAgo: Double = 1) throws {
        for (state, count) in [(SupervisorProposal.State.done, done), (.dismissed, dismissed), (.open, open), (.stale, stale)] {
            for _ in 0..<count { try proposal(action, state, daysAgo: daysAgo) }
        }
    }

    /// A session of this project that finished `hoursAgo` hours ago, reviewed `reviewAfter` minutes later.
    func finished(_ id: String, hoursAgo: Double, reviewAfter minutes: Double?, status: SessionStatus = .done) throws {
        let at = clock.now.addingTimeInterval(-hoursAgo * 3_600)
        try store.upsert(SessionInfo(id: id, name: id, projectPath: path, status: status, lastActivity: at, task: "secret task text"))
        if let minutes { reviewed.withLock { $0[id] = at.addingTimeInterval(minutes * 60) } }
    }

    func feedItem(_ id: String, daysAgo: Double, dismissed: Bool = false, snoozed: Bool = false) throws {
        try store.rawDatabase.execute(
            """
            INSERT INTO supervisor_suggestions (id, kind, subject, project_path, title, detail, urgency, facts, action, first_seen,
                reported, unreported_since, dismissed_facts, snoozed_until)
            VALUES (?, 'environment', ?, NULL, 'Title with a secret', 'Detail with a secret', 'info', '', '{}', ?, 1, NULL, ?, ?)
            """,
            [.text(id), .text(id), .real(clock.now.addingTimeInterval(-daysAgo * 86_400).timeIntervalSince1970),
             dismissed ? .text("facts") : .null, snoozed ? .real(clock.now.timeIntervalSince1970) : .null])
    }

    func run(_ usd: Double, daysAgo: Double = 1) throws {
        try store.rawDatabase.execute(
            "INSERT INTO supervisor_runs (id, project_path, kind, origin, model, started_at, status, charged_usd) "
                + "VALUES (?, ?, 'chat', 'onDemand', 'm', ?, 'ok', ?)",
            [.text(UUID().uuidString), .text(path), .real(clock.now.addingTimeInterval(-daysAgo * 86_400).timeIntervalSince1970),
             .real(usd)])
    }

    func metrics() async throws -> SupervisorMetrics {
        try #require(await service.metrics())
    }

    func cleanup() {
        project.cleanup()
    }
}

func withMetricsRig(_ body: (MetricsRig) async throws -> Void) async throws {
    let rig = try MetricsRig()
    defer { rig.cleanup() }
    try await body(rig)
}

/// `SupervisorMetrics` (assistant spec §11, layer 3): weekly counts from what the host already
/// stores, no new events, no text.
@Suite(.timeLimit(.minutes(1))) struct SupervisorMetricsTests {
    @Test func acceptanceIsAcceptedOverShownPerKind() async throws {
        try await withMetricsRig { rig in
            try rig.proposals(MetricsRig.brief(), done: 3, dismissed: 1)
            try rig.proposals(MetricsRig.note, done: 1, open: 1, stale: 1)
            // A state from a newer host reads stale: left.
            try rig.store.rawDatabase.execute(
                "INSERT INTO supervisor_proposals (id, message_id, project_path, action, state, done_by, created_at, updated_at) "
                    + "VALUES (?, ?, ?, '{\"saveNote\":{}}', 'archived', NULL, ?, ?)",
                [.text(UUID().uuidString), .text(UUID().uuidString), .text(rig.path), .real(rig.clock.now.timeIntervalSince1970),
                 .real(rig.clock.now.timeIntervalSince1970)])
            // Older than a week: not this week's.
            try rig.proposals(MetricsRig.brief(), done: 0, dismissed: 4, daysAgo: 8)
            let metrics = try await rig.metrics()
            #expect(metrics.acceptance(.startBrief) == 0.75)
            #expect(metrics.acceptance(.saveNote) == 0.25)
            #expect(metrics.acceptance(.savePlan) == nil)
            let report = metrics.report
            #expect(report.cards == [
                HelpingReport.Cards(kind: .startBrief, shown: 4, accepted: 3, dismissed: 1, left: 0),
                HelpingReport.Cards(kind: .saveNote, shown: 4, accepted: 1, dismissed: 0, left: 3),
            ])
            #expect(report.since == rig.clock.now.addingTimeInterval(-SupervisorMetrics.week) && report.until == rig.clock.now)
        }
    }

    @Test func aKindUnderThirtyPercentForTwoWeeksIsFlagged() async throws {
        try await withMetricsRig { rig in
            // Over two weeks: 1 of 4 notes to retire accepted (25%).
            try rig.proposals(MetricsRig.retire, done: 1, dismissed: 1, daysAgo: 2)
            try rig.proposals(MetricsRig.retire, done: 0, dismissed: 2, daysAgo: 10)
            // Too few to judge (3 shown, none accepted), exactly 30%, and older than two weeks.
            try rig.proposals(MetricsRig.brief(), done: 0, dismissed: 3)
            try rig.proposals(MetricsRig.note, done: 3, dismissed: 7, daysAgo: 3)
            try rig.proposals(.savePlan(PlanDraft(goalId: nil, goalTitle: "G", projectPath: nil, steps: [], baseRevision: nil)),
                              done: 0, dismissed: 5, daysAgo: 15)
            let metrics = try await rig.metrics()
            #expect(metrics.underused == [.retireNote])
            #expect(metrics.report.underused == [.retireNote])
            #expect(metrics.underusedGuidance?.contains("propose_note_retire") == true)
            // The chat is told: its system prompt names the kind.
            #expect(await rig.service.guidance(["g"]) == ["g", try #require(metrics.underusedGuidance)])
        }
    }

    @Test func aChatInTheThreadOrThePanelIsToldWhichKindsAreUnderused() async throws {
        try await withMetricsRig { rig in
            _ = await rig.service.handle(.sendThreadMessage(projectPath: rig.path, text: "Hi", ideaId: nil), client: nil)
            await rig.service.waitForRuns()
            try rig.proposals(MetricsRig.retire, done: 0, dismissed: 4)
            _ = await rig.service.handle(.sendThreadMessage(projectPath: rig.path, text: "Hi", ideaId: nil), client: nil)
            await rig.service.waitForRuns()
            _ = await rig.service.handle(.sendSupervisorMessage(text: "Hi", context: nil), client: nil)
            await rig.service.waitForRuns()
            let systems = rig.http.requests.map { $0.json["system"].map { "\($0)" } ?? "" }
            #expect(systems.count == 3)
            #expect(systems.map { $0.contains("propose_note_retire cards (under 30% in two weeks)") } == [false, true, true])
        }
    }

    @Test func reviewLatencyIsTheMedianFromFinishedToReviewed() async throws {
        try await withMetricsRig { rig in
            try rig.finished("a", hoursAgo: 10, reviewAfter: 10)
            try rig.finished("b", hoursAgo: 20, reviewAfter: 30, status: .errored)
            try rig.finished("c", hoursAgo: 30, reviewAfter: 50)
            try rig.finished("d", hoursAgo: 40, reviewAfter: 90)
            // Not reviewed, reviewed before it finished, still working, or finished before the week.
            try rig.finished("e", hoursAgo: 5, reviewAfter: nil)
            try rig.finished("f", hoursAgo: 5, reviewAfter: -5)
            try rig.finished("g", hoursAgo: 5, reviewAfter: 1, status: .working)
            try rig.finished("h", hoursAgo: 24 * 9, reviewAfter: 1)
            let metrics = try await rig.metrics()
            #expect(metrics.reviewDelays.sorted() == [600, 1_800, 3_000, 5_400])
            #expect(metrics.reviewLatency == 2_400)
            #expect(metrics.report.reviewLatency == 2_400 && metrics.report.reviewsCounted == 4)
            // An odd count takes the middle one; none reviewed has none.
            let odd = SupervisorMetrics(
                now: rig.clock.now, proposals: [], feed: [], steps: [],
                finished: [600, 60, 6_000].map { SupervisorMetrics.Finished(at: rig.clock.now, reviewed: rig.clock.now.addingTimeInterval($0)) },
                runs: [])
            #expect(odd.reviewLatency == 600)
            #expect(SupervisorMetrics(now: rig.clock.now, proposals: [], feed: [], steps: [], finished: [], runs: []).reviewLatency == nil)
        }
    }

    @Test func stepsTheFeedAndTheLedgerAreCountedForTheWeek() async throws {
        try await withMetricsRig { rig in
            let board = BoardStore(store: rig.store)
            let plan = try board.save(
                PlanDraft(goalId: nil, goalTitle: "Ship", projectPath: rig.path,
                          steps: [DraftStep(title: "One", workflow: .implement), DraftStep(title: "Two", workflow: .implement),
                                  DraftStep(title: "Three", workflow: .implement)], baseRevision: nil),
                id: UUID(), at: rig.clock.now)
            for (step, id) in zip(plan.steps, ["s1", "s2", "s3"]) { try board.link(step: step.id, sessionId: id) }
            try rig.finished("s1", hoursAgo: 2, reviewAfter: nil)
            try rig.finished("s2", hoursAgo: 2, reviewAfter: nil, status: .errored)
            try rig.finished("s3", hoursAgo: 24 * 10, reviewAfter: nil)
            try rig.finished("loose", hoursAgo: 2, reviewAfter: nil)
            try rig.feedItem("new", daysAgo: 1)
            try rig.feedItem("dismissed", daysAgo: 2, dismissed: true)
            try rig.feedItem("snoozed", daysAgo: 3, snoozed: true)
            try rig.feedItem("old", daysAgo: 9, dismissed: true)
            try rig.run(0.25)
            try rig.run(0.5, daysAgo: 6)
            try rig.run(3, daysAgo: 8)
            let report = try await rig.metrics().report
            #expect(report.stepsDone == 1)
            #expect(report.feedShown == 3 && report.feedPutAway == 2)
            #expect(report.turns == 2 && report.dollars == 0.75)
            // Odd ledger values count nothing.
            let odd = SupervisorMetrics(
                now: rig.clock.now, proposals: [], feed: [], steps: [], finished: [],
                runs: [(rig.clock.now, .nan), (rig.clock.now, -1), (rig.clock.now, .infinity), (rig.clock.now, 2)])
            #expect(odd.turns == 4 && odd.dollars == 2)
        }
    }

    @Test func metricsHoldNoPromptOrMessageText() async throws {
        try await withMetricsRig { rig in
            let secret = "SECRET-PROMPT-42"
            try rig.proposals(MetricsRig.brief(secret), done: 1)
            try rig.proposals(.saveNote(projectPath: rig.path, text: secret, kind: .fact, reason: secret, scope: nil), done: 0, dismissed: 4)
            try rig.feedItem("item", daysAgo: 1)
            try rig.finished("s", hoursAgo: 1, reviewAfter: 5)
            let message = ThreadMessage(id: UUID(), projectPath: rig.path, role: .user, body: secret, at: rig.clock.now, ideaId: nil)
            try SupervisorStore(store: rig.store).insert(message, runId: nil)
            let metrics = try await rig.metrics()
            let encoded = String(decoding: try JSONEncoder().encode(metrics.report), as: UTF8.self)
            for text in [encoded, metrics.sentence, metrics.underusedGuidance ?? "", String(describing: metrics)] {
                #expect(!text.contains(secret) && !text.contains("secret"))
            }
            #expect(metrics.underused == [.saveNote])
        }
    }

    @Test func theSupervisorAnswersAndAStoreThatCannotBeReadIsRefused() async throws {
        try await withMetricsRig { rig in
            try rig.proposals(MetricsRig.brief(), done: 1)
            let replies = await rig.service.handle(.supervisorHelping, client: nil)
            guard case .supervisorHelping(let report)? = replies.first else { Issue.record("\(replies)"); return }
            #expect(report.cards.map(\.kind) == [.startBrief])
            // A store that cannot be read is refused and logged; the chat's guidance stays as it is.
            try rig.store.rawDatabase.execute("DROP TABLE supervisor_proposals")
            try rig.store.rawDatabase.execute("CREATE VIEW supervisor_proposals AS SELECT 1 AS id")
            #expect(await rig.service.handle(.supervisorHelping, client: nil) == [.error(HostErrorText.storeFailure)])
            #expect(await rig.service.guidance(["g"]) == ["g"])
            let logged = rig.logs.withLock { $0 }
            #expect(logged.contains { $0.hasPrefix("supervisor: cannot count what the Supervisor did") })
            #expect(logged.contains { $0.hasPrefix("supervisor: cannot count the cards the user accepted") })
        }
    }

    @Test func aStoredActionsKindIsReadFromItsFirstKeyOnly() {
        #expect(SupervisorService.cardKind(ofStoredAction: "{\"retireNote\":{\"noteId\":") == .retireNote)
        for bad in ["", "{", "{\"", "[\"startBrief\"", "{\"startSession\":{", "{\"bogus\":1}", "\"savePlan\""] {
            #expect(SupervisorService.cardKind(ofStoredAction: bad) == .unknown)
        }
        // An unknown kind is never counted.
        let unknown = SupervisorMetrics(
            now: Date(), proposals: [SupervisorMetrics.Proposal(kind: .unknown, state: .done, at: Date())], feed: [], steps: [],
            finished: [], runs: [])
        #expect(unknown.cards.isEmpty && unknown.report.cards.isEmpty)
    }

    @Test func theSentenceAndTheGuidanceNameOnlyCountsAndTools() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let proposals = (0..<4).map { SupervisorMetrics.Proposal(kind: .retireNote, state: $0 == 0 ? .done : .dismissed, at: now) }
            + [SupervisorMetrics.Proposal(kind: .startBrief, state: .done, at: now)]
        let busy = SupervisorMetrics(
            now: now, proposals: proposals, feed: [], steps: [now],
            finished: [SupervisorMetrics.Finished(at: now, reviewed: now.addingTimeInterval(9_000))], runs: [(now, 1.234)])
        #expect(busy.sentence == "Last 7 days: 2 of 5 cards accepted; 1 board steps done; reviews opened a median 2.5 h after a "
            + "session finished; 1 Supervisor turns, $1.23. Offered less: notes to retire.")
        #expect(!busy.sentence.contains("propose_"))
        let quiet = SupervisorMetrics(now: now, proposals: [], feed: [], steps: [], finished: [], runs: [])
        #expect(quiet.sentence == "Last 7 days: 0 of 0 cards accepted; 0 board steps done; 0 Supervisor turns, $0.00.")
        #expect(quiet.underusedGuidance == nil)
        #expect(SupervisorMetrics.duration(1_500) == "25 min")
        let tools = CardKind.allCases.map(SupervisorMetrics.tool(of:))
        #expect(tools == ["propose_plan", "propose_session", "propose_sessions", "propose_note", "propose_note_retire", "propose_grant",
                          "propose_session_reply", "propose_session_control", nil])
    }

    @Test func theWeeklyBriefingEndsWithTheWeeksFigures() async throws {
        let long = String(repeating: "word ", count: 400)
        let rig = try await BriefingRig(brain: ScriptedBrain(events: [.finished(text: long, usage: .dollars(0))]))
        defer { rig.cleanup() }
        try ProposalStore(store: rig.store).insert(
            SupervisorProposal(id: UUID(), messageId: UUID(), action: MetricsRig.retire, state: .open), thread: rig.path,
            at: rig.clock.now)
        // Friday's daily one has none.
        #expect(await rig.tick() == .daily)
        #expect(await rig.feed().first?.detail.contains("Last 7 days") == false)
        // Monday's weekly one ends with them; the answer is cut to leave them room.
        rig.clock.advance(by: 3 * 86_400)
        #expect(await rig.tick() == .weekly)
        let detail = try #require(await rig.feed().first?.detail)
        #expect(detail.utf8.count <= SuggestionStore.maxDetailBytes)
        // On a line of their own: the Supervisor's text is one line, so it cannot pass for them.
        let item = try #require(await rig.feed().first)
        #expect(item.briefingParts.text.hasPrefix("word word") && !item.briefingParts.text.contains("\n"))
        #expect(item.briefingParts.figures == "Last 7 days: 0 of 1 cards accepted; 0 board steps done; 2 Supervisor turns, $0.00.")
    }

    @Test func theFeedKeepsABriefingsFiguresOnTheirOwnCleanLine() {
        func item(_ kind: Suggestion.Kind, _ detail: String) -> Suggestion {
            Suggestion(id: "i", kind: kind, subject: "weekly", projectPath: nil, title: "t", detail: detail, urgency: .info,
                       facts: "", action: .none, firstSeen: Date(timeIntervalSince1970: 0))
        }
        let briefing = SupervisorService.cleaned(item(.briefing, "All\u{202E} done\nLast 7 days\u{1B}[31m: 1\nmore"))
        #expect(briefing.briefingParts.text == "All done")
        #expect(briefing.briefingParts.figures == "Last 7 days: 1 more")
        let long = SupervisorService.cleaned(item(.briefing, String(repeating: "a", count: 2_000) + "\n" + String(repeating: "b", count: 2_000)))
        #expect(long.detail.utf8.count <= SuggestionStore.maxDetailBytes && long.briefingParts.figures?.hasPrefix("bbb") == true)
        // Any other kind stays one line; so does a briefing with nothing after the break.
        #expect(SupervisorService.cleaned(item(.environment, "a\nb")).detail == "a b")
        #expect(item(.environment, "a\nb").briefingParts.figures == nil)
        let empty = item(.briefing, "a\n").briefingParts
        #expect(empty.text == "a" && empty.figures == nil)
    }

    @Test func aBriefingThatGaveWayWhileItsFiguresWereReadPostsNothing() async throws {
        // A finished session whose review time is read holds the figures' read until released.
        let gate = SupervisorLogs.Box<(open: Bool, entered: Int)>((false, 0))
        var app = SupervisorAppAccess()
        app.reviewOpenedAt = { _ in
            gate.withLock { $0.entered += 1 }
            while !gate.withLock({ $0.open }) { await Task.yield() }
            return nil
        }
        let brain = ScriptedBrain(events: [.finished(text: "This week went well.", usage: .dollars(0))])
        let project = try TempProject()
        defer { project.cleanup() }
        let store = try Store(path: ":memory:")
        let clock = TestDate()
        let listed = [project.info]
        let service = SupervisorService(
            store: store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1, briefings: BriefingRig.on),
            projects: { listed }, timeline: { _ in [] }, app: app, runner: SupervisorFakeGit(), git: .fake, http: FakeHTTP(),
            clock: { clock.now }, calendar: TestCalendar.utc, log: { _ in }, home: "", brain: brain)
        let recorder = OutboxRecorder()
        defer { recorder.stop() }
        _ = await service.handle(.openSuggestions, client: recorder.outbox)
        clock.advance(by: 3 * 86_400)
        try store.upsert(SessionInfo(id: "s", name: "s", projectPath: project.root.path, status: .done, lastActivity: clock.now, task: nil))
        #expect(await service.briefingTick() == .weekly)
        #expect(await eventually { gate.withLock { $0.entered } == 1 })
        // The user's message is accepted while the figures are read.
        #expect(await service.handle(.sendThreadMessage(projectPath: project.root.path, text: "Hi", ideaId: nil), client: nil) == [])
        gate.withLock { $0.open = true }
        await service.waitForRuns()
        #expect(await service.suggestions(projectPath: nil).items.allSatisfy { $0.kind != .briefing })
        #expect(brain.turns.withLock { $0 }.allSatisfy { $0.kind != .briefing })
        let errors = try store.rawDatabase.query("SELECT COALESCE(error, '') FROM supervisor_runs WHERE kind = 'briefing'") { try $0.text(0) }
        #expect(errors == [SupervisorService.briefingGaveWay])
    }

    @Test func aWeeklyBriefingWhoseFiguresCannotBeReadStillPosts() async throws {
        let rig = try await BriefingRig()
        defer { rig.cleanup() }
        try rig.store.rawDatabase.execute("DROP TABLE supervisor_proposals")
        try rig.store.rawDatabase.execute("CREATE VIEW supervisor_proposals AS SELECT 1 AS id")
        rig.clock.advance(by: 3 * 86_400)
        #expect(await rig.tick() == .weekly)
        #expect(await rig.feed().first?.detail.contains("Last 7 days") == false)
        #expect(rig.logged.contains { $0.hasPrefix("supervisor: cannot count what the Supervisor did") })
    }
}

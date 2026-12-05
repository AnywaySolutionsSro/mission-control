import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// A supervisor service whose agents' catalogs and project list the test controls: the list
/// can be held (`hold`) so two acts wait at the same point.
struct ProposalRig {
    let service: SupervisorService
    let store: Store
    let project: TempProject
    let clock = TestDate()
    let logs = SupervisorLogs()
    let catalogs = SupervisorLogs.Box<[AgentKind: SessionCatalog]>([:])
    /// Whether the project list answers, and how many asked for it.
    let gate = SupervisorLogs.Box<(open: Bool, asked: Int)>((true, 0))
    /// What the engine says each session changed, when the review was opened, and how many
    /// change lists were asked for.
    let changes = SupervisorLogs.Box<[String: ChangeList]>([:])
    let reviewOpened = SupervisorLogs.Box<[String: Date]>([:])
    let changeReads = SupervisorLogs.Box<Int>(0)

    static let opus = AgentModelOption(id: "opus", label: "Opus", efforts: ["high"], defaultEffort: nil)

    init() throws {
        project = try TempProject()
        store = try Store(path: ":memory:")
        let (listed, gate, catalogs, clock, logs) = ([project.info], gate, catalogs, clock, logs)
        var app = SupervisorAppAccess()
        app.catalog = { agent in catalogs.withLock { $0[agent] } }
        let (changes, reviewOpened, changeReads) = (changes, reviewOpened, changeReads)
        app.changes = { id, _ in
            changeReads.withLock { $0 += 1 }
            return changes.withLock { $0[id] }
        }
        app.reviewOpenedAt = { id in reviewOpened.withLock { $0[id] } }
        service = SupervisorService(
            store: store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1),
            projects: {
                gate.withLock { $0.asked += 1 }
                while !gate.withLock({ $0.open }) { await Task.yield() }
                return listed
            },
            timeline: { _ in [] }, app: app, runner: SupervisorFakeGit(), git: .fake, http: FakeHTTP(), clock: { clock.now },
            calendar: TestCalendar.utc, log: { line in logs.withLock { $0.append(line) } })
    }

    var path: String { project.root.path }
    var board: BoardStore { BoardStore(store: store) }
    var proposals: ProposalStore { ProposalStore(store: store) }
    var notes: SupervisorNotesStore { SupervisorNotesStore(store: store) }

    /// Gives `agent` a catalog with these commands and models.
    func catalog(_ agent: AgentKind = .claude, commands: [String] = [], models: [AgentModelOption] = [opus]) {
        let rows = commands.map {
            AgentCommandInfo(name: $0, summary: "", argumentHint: nil, aliases: [], source: .skill, route: .passthrough, changesUserConfig: false)
        }
        let catalog = SessionCatalog(sessionId: "s-cat", commands: rows, agents: [], models: models, modes: [.rules], mcp: [])
        catalogs.withLock { $0[agent] = catalog }
    }

    /// A supervisor message of `thread` (this project's by default) proposing `action`, stored
    /// and recorded as a run stores it.
    @discardableResult
    func propose(_ action: ThreadAction, thread: String? = nil) async throws -> SupervisorProposal {
        let thread = thread ?? path
        let message = ThreadMessage(
            id: UUID(), projectPath: thread, role: .supervisor, body: "Here it is", at: clock.now, ideaId: nil, action: action)
        if thread == ThreadMessage.globalThread {
            try SupervisorStore(store: store).insertGlobal(message, context: nil, runId: nil)
        } else {
            try SupervisorStore(store: store).insert(message, runId: nil)
        }
        await service.recordProposal(of: message, thread: thread)
        return try #require(try proposals.latest(thread: thread, limit: 1).first).proposal
    }

    func act(_ id: UUID, _ selection: [Int]? = nil) async -> [ServerMessage] {
        await service.handle(.actOnProposal(id: id, selection: selection, proof: nil), client: nil)
    }

    /// A goal of this project with `steps` independent steps.
    func goal(steps: Int = 3) throws -> GoalWithSteps {
        let draft = PlanDraft(
            goalId: nil, goalTitle: "Ship", projectPath: path,
            steps: (0..<steps).map { DraftStep(title: "Step \($0 + 1)", workflow: .implement) }, baseRevision: nil)
        return try board.save(draft, id: UUID(), at: clock.now)
    }

    func brief(step: UUID?, model: String? = nil, prompt: String = "Do the step") -> SessionBrief {
        SessionBrief(
            title: "Step", prompt: prompt, workflow: .implement, agent: .claude, model: model, effort: model == nil ? nil : "high",
            mode: .rules, isolation: .worktree, stepId: step)!
    }

    func open() async -> OutboxRecorder {
        let recorder = OutboxRecorder()
        _ = await service.handle(.openProject(projectPath: path), client: recorder.outbox)
        return recorder
    }

    func cleanup() {
        project.cleanup()
    }
}

func withProposalRig(_ body: (ProposalRig) async throws -> Void) async throws {
    let rig = try ProposalRig()
    defer { rig.cleanup() }
    try await body(rig)
}

extension ServerMessage {
    var proposalValue: SupervisorProposal? {
        if case .proposalUpdated(let proposal) = self { return proposal }
        return nil
    }

    /// The brief and origin of a brief's draft.
    var draftValue: (brief: SessionBrief, origin: StartOrigin)? {
        if case .newSessionDraft(_, _, let brief?, let origin?) = self { return (brief, origin) }
        return nil
    }
}

/// A5: proposals acted on by id. Nothing a proposal names happens without the user's act, and
/// each act checks the proposal again against the state at the click.
@Suite struct SupervisorProposalServiceTests {
    @Test(.timeLimit(.minutes(1))) func actingOnAnUnknownOrDoneProposalIsRefused() async throws {
        try await withProposalRig { r in
            #expect(await r.act(UUID()) == [.error("unknown proposal")])
            let draft = PlanDraft(goalId: nil, goalTitle: "New goal", projectPath: r.path,
                                  steps: [DraftStep(title: "First", workflow: .plan)], baseRevision: nil)
            let p = try await r.propose(.savePlan(draft))
            #expect(await r.act(p.id) == [])
            #expect(try r.board.board().map(\.goal.title) == ["New goal"])
            #expect(await r.act(p.id) == [.error("that proposal was already carried out")])
            #expect(await r.service.handle(.dismissProposalRecord(id: p.id), client: nil) == [.error(SupervisorService.proposalDone)])
            #expect(try r.proposals.record(p.id)?.proposal.doneBy == .user)

            let dismissed = try await r.propose(.savePlan(draft))
            #expect(await r.service.handle(.dismissProposalRecord(id: dismissed.id), client: nil) == [])
            #expect(await r.act(dismissed.id) == [.error(SupervisorService.proposalDismissed)])
            #expect(await r.service.handle(.dismissProposalRecord(id: UUID()), client: nil) == [.error("unknown proposal")])
            #expect(try r.board.board().count == 1)
        }
    }

    @Test(.timeLimit(.minutes(1))) func savingAPlanWhoseGoalChangedMarksTheProposalStale() async throws {
        try await withProposalRig { r in
            let plan = try r.goal(steps: 2)
            let recorder = await r.open()
            defer { recorder.stop() }
            let redraft = PlanDraft(goalId: plan.goal.id, goalTitle: "Ship", projectPath: r.path,
                                    steps: [DraftStep(stepId: plan.steps[0].id, title: "Only one", workflow: .implement)],
                                    baseRevision: plan.goal.revision)
            // The plan changes behind the proposal's back: the save is refused and the card goes stale.
            let p = try await r.propose(.savePlan(redraft))
            try r.board.setManual(.done, step: plan.steps[1].id)
            #expect(await r.act(p.id) == [.error(SupervisorService.planChanged)])
            #expect(await recorder.waitFor { $0.last == .proposalUpdated(p.with(state: .stale)) })
            #expect(try r.board.board()[0].steps.count == 2)

            // A user's edit through the host turns an open draft stale at once.
            let current = try #require(try r.board.board().first)
            let fresh = PlanDraft(goalId: plan.goal.id, goalTitle: "Ship", projectPath: r.path, steps: redraft.steps,
                                  baseRevision: current.goal.revision)
            let second = try await r.propose(.savePlan(fresh))
            #expect(await r.service.handle(.setStep(id: plan.steps[1].id, status: .todo), client: nil) == [])
            #expect(await recorder.waitFor { $0.last == .proposalUpdated(second.with(state: .stale)) })
            #expect(await r.act(second.id) == [.error(SupervisorService.proposalStale)])
            // So does removing the goal.
            let latest = try #require(try r.board.board().first)
            let third = try await r.propose(.savePlan(PlanDraft(
                goalId: plan.goal.id, goalTitle: "Ship", projectPath: r.path, steps: redraft.steps, baseRevision: latest.goal.revision)))
            #expect(await r.service.handle(.removeGoal(id: plan.goal.id), client: nil) == [])
            #expect(try r.proposals.record(third.id)?.proposal.state == .stale)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aPlanThatCannotBeSavedSaysWhy() async throws {
        try await withProposalRig { r in
            let foreign = try await r.propose(.savePlan(PlanDraft(goalId: nil, goalTitle: "X", projectPath: "/nope", steps: [],
                                                                    baseRevision: nil)))
            #expect(await r.act(foreign.id) == [.error(HostErrorText.unknownProject)])
            for index in 0..<BoardLimits.goals { _ = try r.board.save(PlanDraft(goalId: nil, goalTitle: "G\(index)", projectPath: nil,
                                                                                steps: [], baseRevision: nil), id: UUID(), at: r.clock.now) }
            let full = try await r.propose(.savePlan(PlanDraft(goalId: nil, goalTitle: "One more", projectPath: nil, steps: [],
                                                                 baseRevision: nil)))
            #expect(await r.act(full.id) == [.error(SupervisorService.message(for: BoardStore.Failure.full))])
            #expect(try r.proposals.record(full.id)?.proposal.state == .open)
            try r.store.rawDatabase.execute("CREATE TRIGGER goals_broken BEFORE INSERT ON supervisor_goals BEGIN SELECT RAISE(ABORT, 'broken'); END")
            try r.store.rawDatabase.execute("UPDATE supervisor_goals SET status = 'done'")
            #expect(await r.act(full.id) == [.error(HostErrorText.storeFailure)])
        }
    }

    @Test(.timeLimit(.minutes(1))) func twoActsAtOnceCarryAProposalOutOnce() async throws {
        try await withProposalRig { r in
            let plan = try await r.propose(.savePlan(PlanDraft(goalId: nil, goalTitle: "Once", projectPath: r.path, steps: [],
                                                                 baseRevision: nil)))
            let note = try await r.propose(.saveNote(projectPath: r.path, text: "We ship on Fridays", kind: .fact))
            for id in [plan.id, note.id] {
                r.gate.withLock { $0 = (false, 0) }
                async let first = r.act(id)
                async let second = r.act(id)
                #expect(await eventually { r.gate.withLock { $0.asked } == 2 })
                r.gate.withLock { $0.open = true }
                // Either act may win: one carries it out, the other is told it was done.
                let replies = await [first, second]
                #expect(replies.filter(\.isEmpty).count == 1)
                #expect(replies.filter { $0 == [.error(SupervisorService.proposalDone)] }.count == 1)
            }
            #expect(try r.board.board().count == 1)
            #expect(try r.notes.memory(projectPath: r.path).count == 1)
        }
    }

    // MARK: Briefs

    @Test(.timeLimit(.minutes(1))) func aBriefIsCheckedAgainWhenItIsActedOn() async throws {
        try await withProposalRig { r in
            r.catalog(models: [ProposalRig.opus])
            let plan = try r.goal()
            let recorder = await r.open()
            defer { recorder.stop() }
            let p = try await r.propose(.startBrief(r.brief(step: plan.steps[0].id, model: "opus")))
            let replies = await r.act(p.id)
            #expect(replies.compactMap(\.draftValue).map(\.origin) == [StartOrigin(proposal: p.id, brief: 0)])
            #expect(replies == [.newSessionDraft(projectPath: r.path, prompt: "Do the step", brief: r.brief(step: plan.steps[0].id, model: "opus"),
                                                 origin: StartOrigin(proposal: p.id, brief: 0))])
            // No catalog of the agent is known now: refused, and still open.
            r.catalogs.withLock { $0 = [:] }
            #expect(await r.act(p.id) == [.error(SessionBriefCheck.catalogUnknown)])
            #expect(try r.proposals.record(p.id)?.proposal.state == .open)
            // The model's catalog entry vanished: refused, and the proposal is stale.
            r.catalog(models: [])
            let refused = await r.act(p.id)
            #expect(refused.first?.errorText?.hasPrefix(SupervisorService.proposalStale) == true)
            #expect(refused.first?.errorText?.hasSuffix("(unknown model for this agent)") == true)
            #expect(await recorder.waitFor { $0.last == .proposalUpdated(p.with(state: .stale)) })
            #expect(await r.act(p.id) == [.error(SupervisorService.proposalStale)])
        }
    }

    @Test func aBriefsCatalogCommandAndStepAreCheckedAgain() {
        let facts = BriefFixtures.project
        let catalogs = BriefFixtures.catalogs
        func brief(_ prompt: String = "Plan", workflow: DelegationWorkflow = .plan, model: String? = nil, effort: String? = nil,
                   step: UUID? = BriefFixtures.step1) -> SessionBrief {
            SessionBrief(title: "T", prompt: prompt, workflow: workflow, agent: .claude, model: model, effort: effort, mode: .plan,
                         isolation: .sameCheckout, stepId: step)!
        }
        #expect(SessionBriefCheck.recheck(brief("/superpowers:writing-plans Plan"), project: facts, catalogs: catalogs) == nil)
        #expect(SessionBriefCheck.recheck(brief("/superpowers:writing-plans Plan"), project: facts, catalogs: [:])
            == ToolRefusal(SessionBriefCheck.catalogUnknown))
        #expect(SessionBriefCheck.recheck(brief(model: "opus"), project: facts, catalogs: [:])
            == ToolRefusal(SessionBriefCheck.catalogUnknown))
        #expect(SessionBriefCheck.recheck(
            brief("/superpowers:writing-plans Plan"), project: facts,
            catalogs: [.claude: SessionBriefCheck.AgentCatalogFacts(commands: [], models: [])]) == ToolRefusal(SessionBriefCheck.commandGone))
        #expect(SessionBriefCheck.recheck(brief("/superpowers:brainstorming Plan"), project: facts, catalogs: catalogs)
            == ToolRefusal(SessionBriefCheck.commandGone))
        #expect(SessionBriefCheck.recheck(brief(model: "opus", effort: "high"), project: facts, catalogs: catalogs) == nil)
        #expect(SessionBriefCheck.recheck(brief(model: "opus", effort: "max"), project: facts, catalogs: catalogs)
            == ToolRefusal(SessionBriefCheck.unknownEffort))
        #expect(SessionBriefCheck.recheck(brief(step: nil), project: facts, catalogs: [:]) == nil)
        #expect(SessionBriefCheck.recheck(brief(step: BriefFixtures.foreignStep), project: facts, catalogs: [:])
            == ToolRefusal(SessionBriefCheck.unknownStep))
    }

    @Test func aStepThatIsNoLongerFreeTakesNoBrief() throws {
        let goal = BriefFixtures.goal(BriefFixtures.goalId, project: BriefFixtures.path)
        func facts(status: Goal.Status = .active, manual: ManualStatus = .todo, session: String? = nil) -> SessionBriefCheck.ProjectFacts {
            let step = GoalStep(id: BriefFixtures.step1, goalId: goal.id, order: 0, title: "S", note: nil, workflow: .plan,
                                dependsOn: [], manual: manual, sessionId: session, derived: nil)
            let closed = Goal(id: goal.id, title: goal.title, projectPath: goal.projectPath, status: status, follows: false,
                              createdAt: goal.createdAt)
            return SessionBriefCheck.ProjectFacts(path: BriefFixtures.path, board: [GoalWithSteps(goal: closed, steps: [step])])
        }
        func reason(_ facts: SessionBriefCheck.ProjectFacts) -> String? {
            Result { () throws(ToolRefusal) in try SessionBriefCheck.freeStep(BriefFixtures.step1, in: facts) }.failureReason
        }
        #expect(reason(facts()) == nil)
        #expect(reason(facts(status: .done)) == SessionBriefCheck.closedGoal)
        #expect(reason(facts(status: .dropped)) == SessionBriefCheck.closedGoal)
        #expect(reason(facts(session: "s-1")) == SessionBriefCheck.linkedStep)
        #expect(reason(facts(manual: .skipped)) == SessionBriefCheck.settledStep)
        // The model's tool refuses the same steps.
        let input = SessionBriefCheck.Input(title: "", prompt: "Go", workflow: "plan", mode: "plan", stepId: BriefFixtures.step1.uuidString)
        #expect(SessionBriefCheck.check(input, project: facts(session: "s-1"), catalogs: [:]) == .failure(ToolRefusal(SessionBriefCheck.linkedStep)))
    }

    @Test(.timeLimit(.minutes(1))) func aStartFromABriefLinksItsStepToTheNewSession() async throws {
        try await withProposalRig { r in
            let plan = try r.goal()
            let recorder = await r.open()
            defer { recorder.stop() }
            let boardClient = OutboxRecorder()
            _ = await r.service.handle(.openBoard, client: boardClient.outbox)
            defer { boardClient.stop() }
            let p = try await r.propose(.startBrief(r.brief(step: plan.steps[1].id)))
            let origin = try #require(await r.act(p.id).first?.draftValue?.origin)
            #expect(await r.service.startRefusal(origin, projectPath: r.path) == nil)
            await r.service.recordStart(origin, sessionId: "s-new", projectPath: r.path)
            #expect(try r.board.board()[0].steps[1].sessionId == "s-new")
            #expect(await recorder.waitFor { $0.last == .proposalUpdated(p.with(state: .done, doneBy: .user)) })
            #expect(await boardClient.waitFor { $0.compactMap(\.goalValue).last?.steps[1].sessionId == "s-new" })
            #expect(await r.service.startRefusal(origin, projectPath: r.path) == SupervisorService.proposalDone)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aSecondStartOfTheSameBriefIsRefused() async throws {
        try await withProposalRig { r in
            let plan = try r.goal()
            let briefs = plan.steps.map { r.brief(step: $0.id) }
            let p = try await r.propose(.startBriefs(briefs))
            let first = StartOrigin(proposal: p.id, brief: 0)
            #expect(await r.service.startRefusal(first, projectPath: r.path) == nil)
            await r.service.recordStart(first, sessionId: "s-1", projectPath: r.path)
            #expect(await r.service.startRefusal(first, projectPath: r.path) == SupervisorService.alreadyStarted)
            // A second record of the same brief keeps the first session.
            await r.service.recordStart(first, sessionId: "s-9", projectPath: r.path)
            #expect(try r.board.board()[0].steps[0].sessionId == "s-1")
            #expect(try r.proposals.record(p.id)?.proposal.state == .open)
            // The other briefs of the batch still start, each once; then the proposal is done.
            #expect(await r.service.startRefusal(StartOrigin(proposal: p.id, brief: 1), projectPath: r.path) == nil)
            await r.service.recordStart(StartOrigin(proposal: p.id, brief: 1), sessionId: "s-2", projectPath: r.path)
            #expect(try r.proposals.record(p.id)?.proposal.state == .open)
            // A start that failed before its agent began gives its claim back.
            let last = StartOrigin(proposal: p.id, brief: 2)
            #expect(await r.service.startRefusal(last, projectPath: r.path) == nil)
            #expect(await r.service.startRefusal(last, projectPath: r.path) == SupervisorService.alreadyStarted)
            await r.service.releaseStart(last)
            await r.service.releaseStart(StartOrigin(messageId: UUID(), ideaId: nil))
            #expect(await r.service.startRefusal(last, projectPath: r.path) == nil)
            await r.service.recordStart(last, sessionId: "s-3", projectPath: r.path)
            #expect(try r.proposals.record(p.id)?.proposal.state == .done)
            #expect(await r.act(p.id, [0]) == [.error(SupervisorService.proposalDone)])
        }
    }

    @Test(.timeLimit(.minutes(1))) func aStartThatDoesNotMatchItsProposalIsRefused() async throws {
        try await withProposalRig { r in
            let plan = try r.goal()
            let p = try await r.propose(.startBriefs([r.brief(step: plan.steps[0].id), r.brief(step: plan.steps[1].id)]))
            let plain = try await r.propose(.startBrief(r.brief(step: nil)))
            let note = try await r.propose(.saveNote(projectPath: r.path, text: "x"))
            #expect(await r.service.startRefusal(StartOrigin(proposal: UUID()), projectPath: r.path) == SupervisorService.unknownProposal)
            #expect(await r.service.startRefusal(StartOrigin(proposal: p.id, brief: 7), projectPath: r.path) == SupervisorService.unknownProposal)
            #expect(await r.service.startRefusal(StartOrigin(proposal: note.id), projectPath: r.path) == SupervisorService.unknownProposal)
            #expect(await r.service.startRefusal(StartOrigin(proposal: p.id), projectPath: "/elsewhere") == SupervisorService.otherProject)
            #expect(await r.service.startRefusal(StartOrigin(proposal: plain.id), projectPath: r.path) == nil)
            // The step was started some other way since: no second session for it, and no link.
            try r.board.link(step: plan.steps[0].id, sessionId: "s-other")
            #expect(await r.service.startRefusal(StartOrigin(proposal: p.id), projectPath: r.path) == SessionBriefCheck.linkedStep)
            await r.service.recordStart(StartOrigin(proposal: p.id), sessionId: "s-late", projectPath: r.path)
            #expect(try r.board.board()[0].steps[0].sessionId == "s-other")
            #expect(try r.proposals.starts(p.id).isEmpty)
            #expect(await r.service.startRefusal(StartOrigin(proposal: p.id, brief: 1), projectPath: r.path) == nil)
            // Another project's start, or an unknown proposal, records nothing.
            await r.service.recordStart(StartOrigin(proposal: p.id, brief: 1), sessionId: "s-x", projectPath: "/elsewhere")
            await r.service.recordStart(StartOrigin(proposal: UUID()), sessionId: "s-x", projectPath: r.path)
            #expect(try r.proposals.started(p.id).isEmpty)
            // A store that cannot be read refuses (and records nothing); a claim that cannot be
            // given back is logged.
            await r.service.releaseBriefStart(UUID(), brief: 0)
            try r.store.rawDatabase.execute("DROP TABLE supervisor_brief_starts")
            try r.store.rawDatabase.execute("CREATE VIEW supervisor_brief_starts AS SELECT 1 AS proposal_id")
            #expect(await r.service.startRefusal(StartOrigin(proposal: p.id, brief: 1), projectPath: r.path) == HostErrorText.storeFailure)
            await r.service.recordStart(StartOrigin(proposal: p.id, brief: 1), sessionId: "s-y", projectPath: r.path)
            await r.service.releaseStart(StartOrigin(proposal: p.id, brief: 1))
            let logs = r.logs.withLock { $0 }
            #expect(logs.contains { $0.hasPrefix("supervisor: recording a brief's start failed") })
            #expect(logs.contains { $0.hasPrefix("supervisor: releasing a brief's start failed") })
        }
    }

    @Test(.timeLimit(.minutes(1))) func aBatchStartsOnlyTheSelectedRows() async throws {
        try await withProposalRig { r in
            let plan = try r.goal()
            let p = try await r.propose(.startBriefs(plan.steps.map { r.brief(step: $0.id) }))
            let drafts = await r.act(p.id, [0, 2]).compactMap(\.draftValue)
            #expect(drafts.count == 2)
            #expect(drafts.map(\.origin.briefIndex) == [0, 2])
            #expect(drafts.map(\.brief.stepId) == [plan.steps[0].id, plan.steps[2].id])
            for bad in [[], [0, 0], [3], [-1], [0, 1, 2, 0], Array(repeating: 1, count: 100_000)] {
                #expect(await r.act(p.id, bad) == [.error(SupervisorService.badSelection)])
            }
            // A claimed start counts as started, before its session is recorded.
            #expect(await r.service.startRefusal(StartOrigin(proposal: p.id, brief: 0), projectPath: r.path) == nil)
            #expect(await r.act(p.id, [0]) == [.error(SupervisorService.briefsStarted)])
            // All rows: those not started.
            #expect(await r.act(p.id).compactMap(\.draftValue).map(\.origin.briefIndex) == [1, 2])
            // A batch of the panel's thread has no project to start in.
            let global = try await r.propose(.startBrief(r.brief(step: nil)), thread: ThreadMessage.globalThread)
            #expect(await r.act(global.id) == [.error(HostErrorText.unknownProject)])
            r.catalog(.codex, models: [])
            try r.store.rawDatabase.execute("DROP TABLE supervisor_brief_starts")
            try r.store.rawDatabase.execute("CREATE VIEW supervisor_brief_starts AS SELECT 1 AS proposal_id")
            #expect(await r.act(p.id) == [.error(HostErrorText.storeFailure)])
        }
    }

    // MARK: Notes

    @Test(.timeLimit(.minutes(1))) func aProposedNoteIsSavedWithItsKindReasonAndScope() async throws {
        try await withProposalRig { r in
            let recorder = await r.open()
            let panel = OutboxRecorder()
            _ = await r.service.handle(.openSupervisor, client: panel.outbox)
            defer { recorder.stop(); panel.stop() }
            let decision = try await r.propose(.saveNote(projectPath: r.path, text: "Use SQLite", kind: .decision, reason: "one file"))
            #expect(await r.act(decision.id) == [])
            let saved = try #require(try r.notes.memory(projectPath: r.path).first)
            #expect(saved.kind == .decision)
            #expect(saved.reason == "one file")
            #expect(saved.scope == .project)
            #expect(await recorder.waitFor { $0.compactMap(\.projectStateValue).last?.notes.map(\.text) == ["Use SQLite"] })
            #expect(try r.proposals.record(decision.id)?.proposal.state == .done)

            let global = try await r.propose(.saveNote(projectPath: "", text: "Prefer short commits", scope: .global),
                                             thread: ThreadMessage.globalThread)
            #expect(await r.act(global.id) == [])
            #expect(await panel.waitFor { $0.contains { if case .globalNotes(let notes) = $0 { notes.map(\.text) == ["Prefer short commits"] } else { false } } })
            // A note that cannot be saved stays a card: the refusal says why.
            let again = try await r.propose(.saveNote(projectPath: r.path, text: "use sqlite"))
            #expect(await r.act(again.id) == [.error("that note is already saved")])
            #expect(try r.proposals.record(again.id)?.proposal.state == .open)
            let secret = try await r.propose(.saveNote(projectPath: r.path, text: "ghp_" + String(repeating: "a", count: 36)))
            #expect(await r.act(secret.id) == [.error(MemoryTools.secretRefusal)])
            let elsewhere = try await r.propose(.saveNote(projectPath: "/nope", text: "x"))
            #expect(await r.act(elsewhere.id) == [.error(HostErrorText.unknownProject)])
        }
    }

    @Test(.timeLimit(.minutes(1))) func aRetirementDeletesOrReplacesTheNoteItNames() async throws {
        try await withProposalRig { r in
            let old = try r.notes.add("We deploy on Mondays", kind: .fact, reason: nil, scope: r.path, source: nil, id: UUID(), at: r.clock.now)
            let global = try r.notes.add("Tabs", kind: .preference, reason: nil, scope: "", source: nil, id: UUID(), at: r.clock.now)
            let replace = try await r.propose(.retireNote(noteId: old.id, reason: "changed", replacement: "We deploy on Fridays"))
            #expect(await r.act(replace.id) == [])
            #expect(try r.notes.memory(projectPath: r.path).map(\.text) == ["We deploy on Fridays"])
            let delete = try await r.propose(.retireNote(noteId: global.id, reason: "spaces now", replacement: nil))
            #expect(await r.act(delete.id) == [])
            #expect(try r.notes.memory(projectPath: "").isEmpty)
            // The note is gone: the card is stale.
            let gone = try await r.propose(.retireNote(noteId: global.id, reason: "x", replacement: nil))
            #expect(await r.act(gone.id) == [.error("unknown note")])
            #expect(try r.proposals.record(gone.id)?.proposal.state == .stale)
            // Another project's note is not this thread's to retire.
            let foreign = try r.notes.add("Theirs", kind: .fact, reason: nil, scope: "/p/other", source: nil, id: UUID(), at: r.clock.now)
            let crossing = try await r.propose(.retireNote(noteId: foreign.id, reason: "x", replacement: nil))
            #expect(await r.act(crossing.id) == [.error("unknown note")])
            #expect(try r.notes.memory(projectPath: "/p/other").count == 1)
        }
    }

    @Test(.timeLimit(.minutes(1))) func editingANoteIsTheUsersOwnRequestAndNeedsNoProposal() async throws {
        try await withProposalRig { r in
            let note = try r.notes.add("We ship on Fridays", kind: .fact, reason: nil, scope: r.path, source: nil, id: UUID(), at: r.clock.now)
            let global = try r.notes.add("Tabs", kind: .preference, reason: nil, scope: "", source: nil, id: UUID(), at: r.clock.now)
            let recorder = await r.open()
            let panel = OutboxRecorder()
            let opened = await r.service.handle(.openSupervisor, client: panel.outbox)
            defer { recorder.stop(); panel.stop() }
            #expect(opened.contains(.globalNotes(try r.notes.memory(projectPath: ""))))
            #expect(await r.service.handle(.editNote(id: note.id, text: "We ship on Thursdays"), client: nil) == [])
            #expect(await recorder.waitFor { $0.compactMap(\.projectStateValue).last?.notes.map(\.text) == ["We ship on Thursdays"] })
            r.clock.advance(by: 60)
            #expect(await r.service.handle(.confirmNote(id: global.id), client: nil) == [])
            #expect(try r.notes.memory(projectPath: "").first?.confirmedAt == r.clock.now)
            #expect(await panel.waitFor { $0.contains { if case .globalNotes(let notes) = $0 { notes.first?.confirmedAt != nil } else { false } } })
            #expect(await r.service.handle(.confirmNote(id: UUID()), client: nil) == [.error("unknown note")])
            #expect(await r.service.handle(.editNote(id: note.id, text: String(repeating: "x", count: 501)), client: nil)
                == [.error(SupervisorService.longNoteRefusal)])
            #expect(await r.service.handle(.editNote(id: note.id, text: " "), client: nil) == [.error("empty note")])
            // The panel deletes a global note; the page's client deletes nothing it does not list.
            #expect(await r.service.handle(.deleteSupervisorNote(projectPath: "", id: global.id), client: nil) == [])
            #expect(await panel.waitFor { $0.last == .globalNotes([]) })
            try r.store.rawDatabase.execute("CREATE TRIGGER notes_broken BEFORE UPDATE ON supervisor_notes BEGIN SELECT RAISE(ABORT, 'broken'); END")
            #expect(await r.service.handle(.editNote(id: note.id, text: "Again"), client: nil) == [.error(HostErrorText.storeFailure)])
        }
    }

    // MARK: Records

    @Test(.timeLimit(.minutes(1))) func runsRecordTheirProposalsAndClientsGetThemWithTheThread() async throws {
        try await withService { h in
            let note = SupervisorProposalFlowTests.use("propose_note", .object(["text": .string("We ship on Fridays"), "kind": .string("fact")]))
            // A proposal ends the run's turn: the proposing reply is its last request.
            h.http.enqueue(.reply(Responses.message([note], stop: "tool_use")))
            let (recorder, _) = await h.open()
            defer { recorder.stop() }
            #expect(await h.service.handle(.sendThreadMessage(projectPath: h.path, text: "Remember Fridays", ideaId: nil), client: nil) == [])
            await h.service.waitForRuns()
            #expect(await recorder.waitFor { $0.contains { $0.proposalValue != nil } })
            let message = try #require(try await h.service.state(of: h.path).thread.last)
            let (_, replies) = await h.open()
            #expect(replies.compactMap(\.proposalValue).map(\.messageId) == [message.id])

            // A panel message's record reaches the panel's clients the same way. No chat proposes a
            // plan until A6 draws its card (`PlanTools.proposesPlans`), so the message is stored as
            // a run would store it.
            let draft = PlanDraft(goalId: nil, goalTitle: "Ship", projectPath: nil,
                                  steps: [DraftStep(title: "Plan", workflow: .plan)], baseRevision: nil)
            let planned = ThreadMessage(id: UUID(), projectPath: ThreadMessage.globalThread, role: .supervisor, body: "A plan",
                                        at: h.clock.now, ideaId: nil, action: .savePlan(draft))
            try SupervisorStore(store: h.store).insertGlobal(planned, context: nil, runId: nil)
            await h.service.recordProposal(of: planned, thread: ThreadMessage.globalThread)
            let (panel, opened) = await h.openGlobal()
            defer { panel.stop() }
            guard case .savePlan? = opened.compactMap(\.proposalValue).first?.action else { Issue.record("\(opened)"); return }
        }
    }

    @Test(.timeLimit(.minutes(1))) func recordsThatCannotBeKeptOrReadAreLogged() async throws {
        try await withProposalRig { r in
            #expect(await r.service.proposalReplies(for: [], in: r.path).isEmpty)
            // The service made the table at its start: a view in its place breaks every read and write.
            try r.store.rawDatabase.execute("DROP TABLE supervisor_proposals")
            try r.store.rawDatabase.execute("CREATE VIEW supervisor_proposals AS SELECT 1 AS id")
            let message = ThreadMessage(id: UUID(), projectPath: r.path, role: .supervisor, body: "x", at: r.clock.now, ideaId: nil,
                                        action: .saveNote(projectPath: r.path, text: "x"))
            await r.service.recordProposal(of: message, thread: r.path)
            await r.service.recordProposal(of: ThreadMessage(id: UUID(), projectPath: r.path, role: .user, body: "x", at: r.clock.now,
                                                             ideaId: nil, action: .saveNote(projectPath: r.path, text: "x")), thread: r.path)
            #expect(await r.service.proposalReplies(for: [message], in: r.path).isEmpty)
            #expect(await r.act(UUID()) == [.error(HostErrorText.storeFailure)])
            await r.service.staleOpenPlans(goal: UUID(), revision: nil)
            let logs = r.logs.withLock { $0 }
            for prefix in ["supervisor: cannot record a proposal", "supervisor: cannot read the proposals",
                           "supervisor: cannot read a proposal", "supervisor: cannot read the open proposals"] {
                #expect(logs.contains { $0.hasPrefix(prefix) })
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func grantsAndForeignRecordsAreNotCarriedOutHere() async throws {
        try await withProposalRig { r in
            let draft = try #require(GrantDraft(scope: .startSessions(max: 1, modes: [.plan], worktreeOnly: true), projectPath: r.path,
                                                goalId: nil, durationSeconds: 3_600))
            let grant = try await r.propose(.giveGrant(draft))
            #expect(await r.act(grant.id) == [.error(SupervisorService.grantsUnavailable)])
            // A record of an action that is never carried out by id (stored by hand).
            let message = ThreadMessage(id: UUID(), projectPath: r.path, role: .supervisor, body: "x", at: r.clock.now, ideaId: nil)
            try SupervisorStore(store: r.store).insert(message, runId: nil)
            let reply = SupervisorProposal(id: UUID(), messageId: message.id, action: .replyToSession(sessionId: "s", text: "hi"), state: .open)
            try r.proposals.insert(reply, thread: r.path, at: r.clock.now)
            // A record whose message the thread no longer holds is stale.
            let orphan = SupervisorProposal(id: UUID(), messageId: UUID(), action: .saveNote(projectPath: r.path, text: "x"), state: .open)
            try r.proposals.insert(orphan, thread: r.path, at: r.clock.now)
            #expect(await r.act(orphan.id) == [.error(SupervisorService.proposalStale)])
            #expect(try r.proposals.record(orphan.id)?.proposal.state == .stale)
            #expect(await r.act(reply.id) == [.error(SupervisorService.unknownProposal)])
            try r.store.rawDatabase.execute(
                "CREATE TRIGGER proposals_broken BEFORE UPDATE ON supervisor_proposals BEGIN SELECT RAISE(ABORT, 'broken'); END")
            #expect(await r.service.handle(.dismissProposalRecord(id: reply.id), client: nil) == [.error(HostErrorText.storeFailure)])
        }
    }

    // MARK: The engine

    @Test(.timeLimit(.minutes(1))) func withoutASupervisorEveryNewMessageAnswersNotAvailable() async throws {
        try await withHarness { h in
            let id = UUID()
            let goal = Goal(id: id, title: "x", projectPath: nil, status: .active, follows: false, createdAt: h.clock.now)
            let messages: [ClientMessage] = [
                .openBoard, .closeBoard, .saveGoal(goal), .setStep(id: id, status: .done), .removeGoal(id: id),
                .followGoal(id: id, on: true), .actOnProposal(id: id), .dismissProposalRecord(id: id),
                .editNote(id: id, text: "x"), .confirmNote(id: id),
            ]
            for message in messages {
                #expect(await h.engine.handle(message) == [.error("supervisor not available")])
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func theEngineGivesTheAgentsLastKnownCatalog() async throws {
        try await withHarness { h in
            let older = SessionInfo(id: "s-old", name: "a", projectPath: h.projectPath, status: .idle,
                                    lastActivity: h.clock.now, task: nil, agent: .claude)
            let newer = SessionInfo(id: "s-new", name: "b", projectPath: h.projectPath, status: .idle,
                                    lastActivity: h.clock.now.addingTimeInterval(5), task: nil, agent: .claude)
            let bare = SessionInfo(id: "s-bare", name: "c", projectPath: h.projectPath, status: .idle,
                                   lastActivity: h.clock.now.addingTimeInterval(9), task: nil, agent: .claude)
            for session in [older, newer, bare] { try h.store.upsert(session) }
            let catalog = { (id: String, model: String) in
                SessionCatalog(sessionId: id, commands: [], agents: [], models: [AgentModelOption(id: model, label: model, efforts: [],
                                                                                                    defaultEffort: nil)],
                               modes: [.rules], mcp: [])
            }
            await h.engine.catalogArrived(catalog("s-old", "sonnet"), of: older)
            await h.engine.catalogArrived(catalog("s-new", "opus"), of: newer)
            let access = SupervisorAppAccess.reading({ h.engine }, studio: .none)
            #expect(await access.catalog(.claude)?.models.map(\.id) == ["opus"])
            #expect(await access.reviewOpenedAt("s-new") == nil)
            #expect(await access.catalog(.codex) == nil)
            try h.store.rawDatabase.execute("DROP TABLE sessions")
            #expect(await h.engine.supervisorCatalog(agent: .claude) == nil)
        }
    }

    // MARK: Unreviewed changes and concurrent starts

    @Test(.timeLimit(.minutes(1))) func aFinishedSessionsUnreviewedChangesKeepItsStepWithTheUser() async throws {
        try await withProposalRig { r in
            let plan = try r.goal(steps: 4)
            let at = r.clock.now
            for (index, id) in ["s-files", "s-none", "s-gone", "s-work"].enumerated() {
                try r.board.link(step: plan.steps[index].id, sessionId: id)
                try r.store.upsert(SessionInfo(id: id, name: id, projectPath: r.path, status: id == "s-work" ? .working : .done,
                                               lastActivity: at, task: nil))
            }
            let list = { (id: String, files: Int, error: String?) in
                ChangeList(sessionId: id, base: .sessionStart, baseCommit: "abc1234", files: [], totalFiles: files, error: error)
            }
            r.changes.withLock { $0 = ["s-files": list("s-files", 2, nil), "s-none": list("s-none", 0, nil)] }
            let board = OutboxRecorder()
            defer { board.stop() }
            #expect(await r.service.handle(.openBoard, client: board.outbox) == [])
            // Not counted yet: every finished step needs the user; git runs in the background.
            #expect(await board.waitFor { $0.first.map { if case .boardState(let goals) = $0 { goals.first?.steps.map(\.derived) == [.needsYou, .needsYou, .needsYou, .running] } else { false } } ?? false })
            await r.service.waitForReviewCounts()
            // Only the session with nothing to review changed: its goal is pushed with the step finished.
            #expect(await board.waitFor { $0.compactMap(\.goalValue).last?.steps.map(\.derived) == [.needsYou, .finished, .needsYou, .running] })
            #expect(r.changeReads.withLock { $0 } == 3)
            // Counted once per session and activity: no second git read.
            _ = await r.service.boardGoals(projectPath: r.path)
            await r.service.waitForReviewCounts()
            #expect(r.changeReads.withLock { $0 } == 3)
            // The review opened after the session's last activity: reviewed. A list with an error
            // (not a git repository) has nothing to review; one the host does not give counts one.
            r.reviewOpened.withLock { $0 = ["s-files": at.addingTimeInterval(1), "s-gone": at.addingTimeInterval(-1)] }
            #expect(await r.service.boardGoals(projectPath: r.path)[0].steps.map(\.derived) == [.finished, .finished, .needsYou, .running])
            // A session that worked again is counted again.
            try r.store.upsert(SessionInfo(id: "s-gone", name: "s-gone", projectPath: r.path, status: .done,
                                           lastActivity: at.addingTimeInterval(5), task: nil))
            r.changes.withLock { $0["s-gone"] = list("s-gone", 0, "not a git repository") }
            _ = await r.service.boardGoals(projectPath: r.path)
            await r.service.waitForReviewCounts()
            #expect(await r.service.boardGoals(projectPath: r.path)[0].steps[2].derived == .finished)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aHeldGitCountNeitherReordersPushesNorStalesWrongly() async throws {
        try await withProposalRig { r in
            let plan = try r.goal(steps: 2)
            try r.board.link(step: plan.steps[0].id, sessionId: "s-1")
            try r.store.upsert(SessionInfo(id: "s-1", name: "s", projectPath: r.path, status: .done, lastActivity: r.clock.now, task: nil))
            let held = SupervisorLogs.Box<Bool>(true)
            var app = SupervisorAppAccess()
            app.changes = { id, _ in
                while held.withLock({ $0 }) { await Task.yield() }
                return ChangeList(sessionId: id, base: .sessionStart, baseCommit: "a", files: [], totalFiles: 0, error: nil)
            }
            let service = SupervisorService(
                store: r.store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1), projects: { [r.project.info] },
                timeline: { _ in [] }, app: app, runner: SupervisorFakeGit(), git: .fake, http: FakeHTTP(), clock: { r.clock.now },
                calendar: TestCalendar.utc, log: { _ in })
            let board = OutboxRecorder()
            defer { board.stop() }
            _ = await service.handle(.openBoard, client: board.outbox)
            // Two edits while the count is held: pushed in order, each at once.
            #expect(await service.handle(.setStep(id: plan.steps[1].id, status: .done), client: nil) == [])
            #expect(await service.handle(.setStep(id: plan.steps[1].id, status: .skipped), client: nil) == [])
            let current = try #require(try r.board.board().first)
            let message = ThreadMessage(id: UUID(), projectPath: r.path, role: .supervisor, body: "x", at: r.clock.now, ideaId: nil,
                                        action: .savePlan(PlanDraft(goalId: plan.goal.id, goalTitle: "Ship", projectPath: r.path,
                                                                    steps: [DraftStep(title: "One", workflow: .plan)],
                                                                    baseRevision: current.goal.revision)))
            try SupervisorStore(store: r.store).insert(message, runId: nil)
            await service.recordProposal(of: message, thread: r.path)
            held.withLock { $0 = false }
            await service.waitForReviewCounts()
            let pushed = board.messages.compactMap(\.goalValue)
            #expect(pushed.map(\.goal.revision) == pushed.map(\.goal.revision).sorted())
            #expect(pushed.last?.goal.revision == current.goal.revision)
            #expect(pushed.last?.steps[0].derived == .finished)
            // The draft made against the current revision is still open.
            #expect(try r.proposals.latest(thread: r.path, limit: 1).first?.proposal.state == .open)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aColdBoardCountsThreeAtATimeAndClosingItCancelsThem() async throws {
        try await withProposalRig { r in
            let plan = try r.goal(steps: 12)
            for (index, step) in plan.steps.enumerated() {
                try r.board.link(step: step.id, sessionId: "s-\(index)")
                try r.store.upsert(SessionInfo(id: "s-\(index)", name: "s", projectPath: r.path, status: .done,
                                               lastActivity: r.clock.now, task: nil))
            }
            // A closed goal's finished sessions are not counted.
            let closed = try r.goal(steps: 1)
            try r.board.link(step: closed.steps[0].id, sessionId: "s-closed")
            try r.store.upsert(SessionInfo(id: "s-closed", name: "s", projectPath: r.path, status: .done,
                                           lastActivity: r.clock.now, task: nil))
            try r.board.setGoal(closed.goal.id, status: .done, follows: nil)
            let state = SupervisorLogs.Box<(held: Bool, running: Int, most: Int, started: Int)>((true, 0, 0, 0))
            var app = SupervisorAppAccess()
            app.changes = { id, _ in
                state.withLock { $0.running += 1; $0.started += 1; $0.most = max($0.most, $0.running) }
                while state.withLock({ $0.held }) { await Task.yield() }
                state.withLock { $0.running -= 1 }
                return ChangeList(sessionId: id, base: .sessionStart, baseCommit: "a", files: [], totalFiles: 0, error: nil)
            }
            let service = SupervisorService(
                store: r.store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1), projects: { [r.project.info] },
                timeline: { _ in [] }, app: app, runner: SupervisorFakeGit(), git: .fake, http: FakeHTTP(), clock: { r.clock.now },
                calendar: TestCalendar.utc, log: { _ in })
            let board = OutboxRecorder()
            defer { board.stop() }
            _ = await service.handle(.openBoard, client: board.outbox)
            #expect(await eventually { state.withLock { $0.started } == SupervisorService.maxReviewCountsInFlight })
            #expect(await service.reviewQueue.count == 12 - SupervisorService.maxReviewCountsInFlight)
            // The closed goal's step reads finished with no count.
            #expect(await board.waitFor { $0.contains { if case .boardState(let goals) = $0 { goals.last?.steps.first?.derived == .finished } else { false } } })
            // The last board client leaves: queued counts are dropped, running ones cancelled.
            #expect(await service.handle(.closeBoard, client: board.outbox) == [])
            #expect(await service.reviewQueue.isEmpty)
            #expect(await service.reviewTasks.isEmpty)
            state.withLock { $0.held = false }
            #expect(await eventually { state.withLock { $0.running } == 0 })
            await service.waitForReviewCounts()
            let seen = state.withLock { $0 }
            #expect(seen.most <= SupervisorService.maxReviewCountsInFlight)
            #expect(seen.started == SupervisorService.maxReviewCountsInFlight)
            #expect(await service.reviewCounts.count == 0)
            // A client still on the board, or a run in flight, keeps them; stopping cancels them.
            await service.cancelUnwatchedReviewCounts()
            service.stopInitiative()
        }
    }

    @Test(.timeLimit(.minutes(1))) func reviewCountsDropTheLeastRecentlyUsedOne() {
        var counts = ReviewCounts()
        let at = Date(timeIntervalSince1970: 0)
        for index in 0..<ReviewCounts.capacity { counts.set("s-\(index)", at: at, files: index) }
        #expect(counts.files(of: "s-0", at: at) == 0)
        #expect(counts.files(of: "s-0", at: at.addingTimeInterval(1)) == nil)
        counts.set("s-new", at: at, files: 9)
        #expect(counts.count == ReviewCounts.capacity)
        #expect(counts.contains("s-0") && !counts.contains("s-1") && counts.contains("s-new"))
        counts.set("s-new", at: at, files: 3)
        #expect(counts.count == ReviewCounts.capacity && counts.files(of: "s-new", at: at) == 3)
    }

    /// An engine whose supervisor holds a brief for one step of this project.
    static func engineWithBrief(
        _ harness: EngineHarness, drivers: [AgentKind: ScriptedRuntime.Driver] = DriveScripts.drivers
    ) async throws -> (HostEngine, SupervisorService, StartOrigin) {
        let project = ProjectInfo(name: "demo", path: harness.projectPath)
        let supervisor = SupervisorService(
            store: harness.store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1),
            projects: { [project] }, timeline: { _ in [] }, runner: SupervisorFakeGit(), git: .fake, http: FakeHTTP(),
            clock: { harness.clock.now }, calendar: TestCalendar.utc, log: { _ in })
        let engine = HostEngine(
            store: harness.store, rules: RuleEngine(home: HostEngine.noHome),
            tmux: TmuxController(runner: harness.runner, tmux: URL(fileURLWithPath: "/opt/homebrew/bin/tmux"), server: "mc-fake"),
            notifier: nil, paths: harness.paths, config: harness.config, clock: { harness.clock.now }, supervisor: supervisor, gitTools: .none, hookProcesses: FakeHookProcesses(),
            git: .none(hostRoot: harness.paths.root), review: .none,
            runtime: ScriptedRuntime.runtime(scripts: DriveScripts.idle, clock: { Date() }, drivers: drivers).0,
            agentEnvironment: { ["HOME": harness.base.appendingPathComponent("home").path] }, orphanProbe: DriveScripts.probe)
        let plan = try BoardStore(store: harness.store).save(
            PlanDraft(goalId: nil, goalTitle: "Ship", projectPath: harness.projectPath,
                      steps: [DraftStep(title: "One", workflow: .implement)], baseRevision: nil),
            id: UUID(), at: harness.clock.now)
        let brief = SessionBrief(title: "One", prompt: "Do it", workflow: .implement, agent: .claude, model: nil, effort: nil,
                                 mode: .rules, isolation: .sameCheckout, stepId: plan.steps[0].id)!
        let message = ThreadMessage(id: UUID(), projectPath: harness.projectPath, role: .supervisor, body: "x",
                                    at: harness.clock.now, ideaId: nil, action: .startBrief(brief))
        try SupervisorStore(store: harness.store).insert(message, runId: nil)
        await supervisor.recordProposal(of: message, thread: harness.projectPath)
        let record = try #require(try ProposalStore(store: harness.store).latest(thread: harness.projectPath, limit: 1).first)
        return (engine, supervisor, StartOrigin(proposal: record.proposal.id, brief: 0))
    }

    @Test(.timeLimit(.minutes(1))) func twoClicksAtOnceStartOneSession() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, _, origin) = try await Self.engineWithBrief(harness)
        let start = ClientMessage.startSession(projectPath: harness.projectPath, prompt: "Do it", origin: origin)
        async let first = engine.handle(start)
        async let second = engine.handle(start)
        // Either click may win: one starts the session, the other is told it already started.
        let replies = await [first, second]
        #expect(replies.filter(\.isStarted).count == 1)
        #expect(replies.filter { $0 == [.error(SupervisorService.alreadyStarted)] }.count == 1)
        #expect(try harness.store.sessions().count == 1)
        let session = try #require(try harness.store.sessions().first)
        #expect(try BoardStore(store: harness.store).board()[0].steps[0].sessionId == session.id)
    }

    @Test(.timeLimit(.minutes(1))) func aBriefStartsOnlyAsStoredAndALaptopProvesThatContent() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, supervisor, origin) = try await Self.engineWithBrief(harness)
        let id = try #require(origin.proposalId)
        let brief = try #require(try supervisor.storedBrief(id, index: 0))
        // Anything but the brief as stored is not its start, and claims nothing.
        for changed in [
            ClientMessage.startSession(projectPath: harness.projectPath, prompt: "Do it better", origin: origin),
            .startSession(projectPath: harness.projectPath, prompt: "Do it", permissionMode: .plan, origin: origin),
        ] {
            #expect(await engine.handle(changed) == [.error(SupervisorService.briefChanged)])
        }
        // The other fields, as the engine compares them (an agent change or a model the host
        // cannot launch is refused before this check).
        func matches(agent: AgentKind = .claude, model: String? = nil, effort: String? = nil, isolation: SessionIsolation = .sameCheckout) -> Bool {
            SupervisorService.startMatches(
                brief, prompt: "Do it", mode: .rules, isolation: isolation, agent: agent, model: model, effort: effort)
        }
        #expect(matches() && !matches(agent: .codex) && !matches(model: "opus") && !matches(effort: "high") && !matches(isolation: .worktree))
        #expect(try ProposalStore(store: harness.store).starts(id).isEmpty)
        // From a laptop, even in rules mode, a start needs a proof of exactly this brief.
        let laptop = LaptopKey()
        let client = ClientOutbox()
        client.setFeatures(ClientFeature.current)
        client.setPresence(.remote(key: laptop.raw))
        func start(_ proof: PresenceProof?) async -> [ServerMessage] {
            await engine.handle(
                .startSession(projectPath: harness.projectPath, prompt: "Do it", permissionMode: .rules, proof: proof, origin: origin),
                client: client)
        }
        #expect(await start(nil) == [.error(PresenceGate.Refusal.missing.message)])
        let modeOnly = try laptop.proof(.start(projectPath: harness.projectPath, mode: .rules), at: harness.clock.now)
        #expect(await start(modeOnly) == [.error(PresenceGate.Refusal.invalid.message)])
        let other = try #require(SessionBrief(
            title: "One", prompt: "Do it", workflow: .implement, agent: .claude, model: nil, effort: nil, mode: .plan,
            isolation: .sameCheckout, stepId: brief.stepId))
        let otherProof = try laptop.proof(.startBrief(proposalId: id, brief: 0, content: other), at: harness.clock.now)
        #expect(await start(otherProof) == [.error(PresenceGate.Refusal.invalid.message)])
        let proof = try laptop.proof(.startBrief(proposalId: id, brief: 0, content: brief), at: harness.clock.now)
        #expect(await start(proof).isStarted)
        #expect(try harness.store.sessions().count == 1)
        // A record the host does not hold has no statement: the request is refused outright.
        await #expect(throws: ToolRefusal(SupervisorService.unknownProposal)) {
            try await engine.presenceStatement(for: .startSession(
                projectPath: harness.projectPath, prompt: "x", origin: StartOrigin(proposal: UUID(), brief: 2)))
        }
        #expect(try supervisor.storedBrief(id, index: 1) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aStartThatFailsBeforeItsAgentGivesItsClaimBack() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, _, origin) = try await Self.engineWithBrief(harness)
        let start = ClientMessage.startSession(projectPath: harness.projectPath, prompt: "Do it", origin: origin)
        try harness.store.rawDatabase.execute(
            "CREATE TRIGGER sessions_broken BEFORE INSERT ON sessions BEGIN SELECT RAISE(ABORT, 'broken'); END")
        #expect(await engine.handle(start) == [.error(HostEngine.startFailed)])
        try harness.store.rawDatabase.execute("DROP TRIGGER sessions_broken")
        // The session is stored but its launch fails before the agent (its first event cannot be
        // kept): rolled back, the claim given back again.
        try harness.store.rawDatabase.execute(
            "CREATE TRIGGER events_broken BEFORE INSERT ON events BEGIN SELECT RAISE(ABORT, 'broken'); END")
        #expect(await engine.handle(start).isStartFailure())
        try harness.store.rawDatabase.execute("DROP TRIGGER events_broken")
        #expect(try harness.store.sessions().isEmpty)
        #expect(await engine.handle(start).isStarted)
        #expect(try harness.store.sessions().count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aStartThatFailsAfterItsAgentKeepsItsClaimAndStalesTheProposal() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        // No driver: the agent cannot be made once its launch began.
        let (engine, supervisor, origin) = try await Self.engineWithBrief(harness, drivers: [:])
        let start = ClientMessage.startSession(projectPath: harness.projectPath, prompt: "Do it", origin: origin)
        #expect(await engine.handle(start).first?.errorText?.hasPrefix(HostEngine.startFailed) == true)
        let proposals = ProposalStore(store: harness.store)
        #expect(try proposals.starts(try #require(origin.proposalId)) == [0])
        #expect(try proposals.record(try #require(origin.proposalId))?.proposal.state == .stale)
        #expect(await supervisor.startRefusal(origin, projectPath: harness.projectPath) == SupervisorService.proposalStale)
        // An unknown or a v1 origin changes nothing.
        await supervisor.abandonStart(StartOrigin(proposal: UUID()))
        await supervisor.abandonStart(StartOrigin(messageId: UUID(), ideaId: nil))
    }
}

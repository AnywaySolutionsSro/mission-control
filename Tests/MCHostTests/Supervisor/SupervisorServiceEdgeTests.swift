import Foundation
import MCCore
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// The Supervisor's refusal and failure branches around the board, briefs, revisions and
/// starts: an unlisted project, a step taken meanwhile, a claim lost in the store, or a store
/// that cannot be read refuses, and says so.
@Suite(.timeLimit(.minutes(1))) struct SupervisorServiceEdgeTests {
    typealias Tests = SupervisorProposalServiceTests

    /// A service over `harness`'s store that lists `projects` and keeps its log.
    static func service(_ harness: EngineHarness, projects: [ProjectInfo], logs: SupervisorLogs) -> SupervisorService {
        SupervisorService(
            store: harness.store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1), projects: { projects },
            timeline: { _ in [] }, runner: SupervisorFakeGit(), git: .fake, http: FakeHTTP(), clock: { harness.clock.now },
            calendar: TestCalendar.utc, log: { line in logs.withLock { $0.append(line) } })
    }

    static func revised(_ stored: SessionBrief, prompt: String = "Do it, with tests") -> SessionBrief {
        SessionBrief(
            title: stored.title, prompt: prompt, workflow: stored.workflow, agent: stored.agent, model: stored.model,
            effort: stored.effort, mode: stored.mode, isolation: stored.isolation, stepId: stored.stepId)!
    }

    // MARK: The board

    @Test func anOrderOfAnUnlistedProjectsGoalsIsRefusedAndClosingNeedsNoClient() async throws {
        try await withService { h in
            let plan = try h.goal(project: "/projects/not-listed")
            #expect(await h.service.handle(.orderGoals(ids: [plan.goal.id]), client: nil) == [.error(HostErrorText.unknownProject)])
            // A close with no client leaves every client that opened the board.
            let (recorder, _) = await h.openBoard()
            defer { recorder.stop() }
            #expect(await h.service.handle(.closeBoard, client: nil) == [])
            #expect(await h.service.subscribers[SupervisorService.boardKey]?.count == 1)
        }
    }

    @Test func savingOnlyTheFollowSwitchChangesIt() async throws {
        try await withService { h in
            let goal = try h.goal().goal
            let following = Goal(
                id: goal.id, title: goal.title, projectPath: goal.projectPath, status: goal.status, follows: !goal.follows,
                createdAt: goal.createdAt, revision: goal.revision)
            #expect(await h.service.handle(.saveGoal(following), client: nil) == [])
            #expect(try h.board.board().first?.goal.follows == !goal.follows)
            #expect(try h.board.board().first?.goal.status == goal.status)
        }
    }

    @Test func aChangeOfAGoalThatIsGoneLogsNothing() async throws {
        try await withService { h in
            await h.service.goalChanged(UUID())
            #expect(h.logs.withLock { $0 }.isEmpty)
        }
    }

    // MARK: Review counts

    @Test func aCountTakenAtAnotherLastActivityIsNotThisOnes() async throws {
        try await withService { h in
            let plan = try h.goal(steps: 1)
            try h.board.link(step: plan.steps[0].id, sessionId: "s-1")
            try h.store.upsert(SessionInfo(id: "s-1", name: "w", projectPath: h.path, status: .done, lastActivity: h.clock.now, task: nil))
            let earlier = h.clock.now.addingTimeInterval(-60)
            let linked = try h.board.board()
            let stale = try await h.service.derive(linked, review: ["s-1": (at: earlier, files: 0)])
            let missing = try await h.service.derive(linked, review: [:])
            #expect(stale == missing && stale[0].steps[0].sessionId == "s-1")
            let counted = try await h.service.derive(linked, review: ["s-1": (at: h.clock.now, files: 0)])
            #expect(counted != missing)
        }
    }

    @Test func aStoreThatCannotBeReadShowsNoOpenProposalAndNoCountedGoal() async throws {
        try await withService { h in
            _ = try h.goal()
            _ = try ProposalStore(store: h.store).open()
            try GrantRefusalTests.breakTable("supervisor_proposals", in: h.store)
            #expect(await h.service.openRecords().isEmpty)
            try GrantRefusalTests.breakTable("supervisor_goals", in: h.store)
            let session = SessionInfo(id: "s-1", name: "w", projectPath: h.path, status: .done, lastActivity: h.clock.now, task: nil)
            await h.service.reviewCountArrived(session, files: 0, generation: await h.service.reviewGeneration)
            let logs = h.logs.withLock { $0 }
            #expect(logs.contains { $0.hasPrefix("supervisor: cannot read the open proposals") })
            #expect(logs.contains { $0.hasPrefix("supervisor: cannot read the board after a review count") })
        }
    }

    // MARK: Revisions and starts

    @Test func aRevisionIsRefusedForAnUnlistedProjectATakenStepOrABoardThatCannotBeRead() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (_, supervisor, origin) = try await Tests.engineWithBrief(harness)
        let id = try #require(origin.proposalId)
        let stored = try #require(try supervisor.storedBrief(id, index: 0))
        let ask = ClientMessage.reviseBrief(proposalId: id, brief: 0, revised: Self.revised(stored))
        let unlisted = Self.service(harness, projects: [], logs: SupervisorLogs())
        #expect(await unlisted.handle(ask, client: nil) == [.error(HostErrorText.unknownProject)])
        // The step was taken by another session meanwhile.
        try BoardStore(store: harness.store).link(step: try #require(stored.stepId), sessionId: "s-other")
        let taken = await supervisor.handle(ask, client: nil)
        #expect(taken.count == 1 && taken.first?.errorText != nil && taken != [.error(HostErrorText.storeFailure)])
        #expect(try supervisor.storedBrief(id, index: 0, revision: 1) == nil)
        try GrantRefusalTests.breakTable("supervisor_goals", in: harness.store)
        #expect(await supervisor.handle(ask, client: nil) == [.error(HostErrorText.storeFailure)])
    }

    @Test func aStartOfARevisionNamesBriefZeroAndAReleaseGivesItsClaimBack() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (_, supervisor, origin) = try await Tests.engineWithBrief(harness)
        let id = try #require(origin.proposalId)
        let stored = try #require(try supervisor.storedBrief(id, index: 0))
        _ = await supervisor.handle(.reviseBrief(proposalId: id, brief: 0, revised: Self.revised(stored)), client: nil)
        let path = harness.projectPath
        #expect(await supervisor.startRefusal(StartOrigin(proposal: id, revision: 1), projectPath: path) == nil)
        #expect(await supervisor.startRefusal(StartOrigin(proposal: id, brief: 0), projectPath: path) == SupervisorService.alreadyStarted)
        await supervisor.releaseStart(StartOrigin(proposal: id))
        #expect(await supervisor.startRefusal(StartOrigin(proposal: id, brief: 0), projectPath: path) == nil)
    }

    @Test func aClaimAnotherStartWonInTheStoreIsRefused() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (_, supervisor, origin) = try await Tests.engineWithBrief(harness)
        let id = try #require(origin.proposalId)
        try harness.store.rawDatabase.execute(
            "CREATE TRIGGER lost_claim BEFORE INSERT ON supervisor_brief_starts BEGIN SELECT RAISE(IGNORE); END")
        #expect(await supervisor.startRefusal(StartOrigin(proposal: id, brief: 0), projectPath: harness.projectPath)
            == SupervisorService.alreadyStarted)
    }

    @Test func aStartWhoseStepWasTakenMeanwhileLinksNothing() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (_, supervisor, origin) = try await Tests.engineWithBrief(harness)
        let id = try #require(origin.proposalId)
        let step = try #require(try supervisor.storedBrief(id, index: 0)?.stepId)
        #expect(await supervisor.startRefusal(StartOrigin(proposal: id, brief: 0), projectPath: harness.projectPath) == nil)
        let board = BoardStore(store: harness.store)
        try board.link(step: step, sessionId: "s-other")
        await supervisor.recordStart(StartOrigin(proposal: id, brief: 0), sessionId: "s-1", projectPath: harness.projectPath)
        #expect(try board.board().flatMap(\.steps).first { $0.id == step }?.sessionId == "s-other")
    }

    @Test func briefsOfAnUnknownRecordAreNotDraftedAndAFailedStartThatCannotBeReadIsLogged() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (_, supervisor, origin) = try await Tests.engineWithBrief(harness)
        let id = try #require(origin.proposalId)
        let stored = try #require(try supervisor.storedBrief(id, index: 0))
        let unknown = ProposalStore.Record(
            proposal: SupervisorProposal(id: UUID(), messageId: UUID(), action: .startBrief(stored), state: .open),
            thread: harness.projectPath)
        #expect(await supervisor.draftBriefs([stored], selection: nil, unknown) == [.error(SupervisorService.unknownProposal)])
        let logs = SupervisorLogs()
        let logging = Self.service(harness, projects: [ProjectInfo(name: "demo", path: harness.projectPath)], logs: logs)
        try GrantRefusalTests.breakTable("supervisor_proposals", in: harness.store)
        await logging.abandonBriefStart(id)
        #expect(logs.withLock { $0 }.contains { $0.hasPrefix("supervisor: cannot read a failed brief's proposal") })
    }

    @Test func aBriefThatLeavesItsAgentToTheProjectMatchesAStartOfEitherAgent() throws {
        let brief = try #require(SessionBrief(
            title: "One", prompt: "Do it", workflow: .implement, agent: nil, model: nil, effort: nil, mode: .rules,
            isolation: .sameCheckout, stepId: nil))
        for agent in [AgentKind.claude, .codex] {
            #expect(SupervisorService.startMatches(
                brief, prompt: "Do it", mode: .rules, isolation: .sameCheckout, agent: agent, model: nil, effort: nil))
        }
        #expect(!SupervisorService.startMatches(
            brief, prompt: "Do it", mode: .plan, isolation: .sameCheckout, agent: .claude, model: nil, effort: nil))
    }

    // MARK: The service's own defaults

    @Test func theDefaultDraftSleepWaitsTheTimeAsked() async throws {
        try await withService { h in
            let sleep = await h.service.draftSleep
            let start = ContinuousClock.now
            await sleep(0.05)
            #expect(ContinuousClock.now - start >= .milliseconds(50))
        }
    }

    @Test func aConfigChangeCountsItsFolderAndItsProject() {
        #expect(SupervisorService.actionBytes(.configChange(files: [], backupFolder: "abc")) == 3)
        #expect(SupervisorService.actionBytes(.configChange(files: [], backupFolder: "abc", projectPath: "/p")) == 5)
    }

    @Test func aTaskWithNoProjectLookupKnowsNoProjectAndAConfigChangeHasItsOwnWords() {
        let task = SupervisorTask(kind: .summary, system: "s", user: "u", files: nil, fence: UntrustedFence())
        guard case .unknown = task.project("demo") else {
            Issue.record("a task with no lookup found a project")
            return
        }
        #expect(SupervisorAgent.defaultText(for: .configChange(files: [], backupFolder: "x")) == SupervisorAgent.configChangeProposalText)
    }
}

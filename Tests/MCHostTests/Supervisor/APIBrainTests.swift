import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A spend gate that records what it settled and may refuse.
final class BrainGate: Sendable {
    private let state = Mutex<(reserved: [Double], charged: [Double])>(([], []))
    private let refusal: String?

    init(refusal: String? = nil) {
        self.refusal = refusal
    }

    var charged: [Double] { state.withLock { $0.charged } }
    var reserved: [Double] { state.withLock { $0.reserved } }

    var gate: SupervisorSpendGate {
        SupervisorSpendGate(
            reserve: { amount in
                self.state.withLock { $0.reserved.append(amount) }
                return self.refusal
            },
            settle: { _, charged, _ in self.state.withLock { $0.charged.append(charged) } })
    }
}

/// An HTTP fake whose request never answers: it waits until its task is cancelled.
final class HangingHTTP: HTTPExchanging, Sendable {
    private let state = Mutex<(started: Bool, cancelled: Bool)>((false, false))

    var started: Bool { state.withLock { $0.started } }
    var cancelled: Bool { state.withLock { $0.cancelled } }

    func post(_ url: URL, body: Data, headers: [String: String]) async throws -> HTTPReply {
        state.withLock { $0.started = true }
        do {
            try await Task.sleep(for: .seconds(600))
        } catch {
            state.withLock { $0.cancelled = true }
            throw error
        }
        return Responses.text("too late")
    }
}

/// A brain that answers every turn with the same events and records the turns.
struct ScriptedBrain: SupervisorBrain {
    let events: [BrainEvent]
    let turns = SupervisorLogs.Box<[BrainTurn]>([])
    let cancelled = SupervisorLogs.Box<[ThreadKey]>([])

    func turn(_ input: BrainTurn) -> AsyncStream<BrainEvent> {
        turns.withLock { $0.append(input) }
        return AsyncStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish()
        }
    }

    func cancel(thread: ThreadKey) async {
        cancelled.withLock { $0.append(thread) }
    }
}

func events(of stream: AsyncStream<BrainEvent>) async -> [BrainEvent] {
    var all: [BrainEvent] = []
    for await event in stream { all.append(event) }
    return all
}

/// A1: the brain seam. `APIBrain` is today's agent behind it; the service reads only events.
@Suite(.timeLimit(.minutes(1))) struct APIBrainTests {
    static let fence = UntrustedFence(nonce: "brainnonce")
    static let reply = ThreadAction.replyToSession(sessionId: "s1", text: "hi")
    /// What one default fake response is charged: 1000 tokens in, 100 out, on Sonnet, with the margin.
    static let oneRequestUSD = ModelPrice.of(SupervisorRunKind.chat.model).cost(usage(1000, 100)) * BudgetPolicy.costMargin

    static func usage(_ input: Int, _ output: Int) -> SupervisorUsage {
        var usage = SupervisorUsage()
        usage.inputTokens = input
        usage.outputTokens = output
        return usage
    }

    static func brain(_ http: any HTTPExchanging, keys: FakeKeys = FakeKeys()) -> APIBrain {
        APIBrain(agent: SupervisorAgent(client: AnthropicClient(http: http), keys: keys))
    }

    static func turn(_ project: TempProject, kind: SupervisorRunKind = .chat, gate: BrainGate = BrainGate()) -> BrainTurn {
        let session = SessionInfo(id: "s1", name: "demo", projectPath: project.root.path, status: .working, lastActivity: Date(), task: nil)
        return BrainTurn(
            thread: .project(project.root.path), kind: kind, origin: .onDemand,
            prompt: BrainPrompt(system: "s", user: "u", fence: fence),
            tools: ToolContext(
                kind: kind, files: ProjectFiles(root: project.root), projectPath: project.root.path, allowsProposals: true,
                isProjectThread: true, sessions: [session]),
            gate: gate.gate)
    }

    static func withProject(_ body: (TempProject) async throws -> Void) async throws {
        let project = try TempProject()
        defer { project.cleanup() }
        try await body(project)
    }

    // MARK: - The API brain

    @Test func theAPIBrainEndsWithFinishedAndItsUsage() async throws {
        try await Self.withProject { project in
            let gate = BrainGate()
            let brain = Self.brain(FakeHTTP([.reply(Responses.text("ok"))]))
            let all = await events(of: brain.turn(Self.turn(project, gate: gate)))
            #expect(all == [.finished(text: "ok", usage: .dollars(Self.oneRequestUSD))])
            #expect(Self.oneRequestUSD > 0.004 && Self.oneRequestUSD < 0.005)
            // The run's own gate still settles every request: the usage is only what it reports.
            #expect(gate.charged == [Self.oneRequestUSD])
            #expect(gate.reserved.count == 1)
        }
    }

    @Test func theUsageIsTheSumOfEveryRequestOfTheTurn() async throws {
        try await Self.withProject { project in
            let http = FakeHTTP([
                .reply(Responses.toolUse("list_dir", .object(["path": .string(".")]))), .reply(Responses.text("done")),
            ])
            let gate = BrainGate()
            let all = await events(of: Self.brain(http).turn(Self.turn(project, gate: gate)))
            #expect(all == [.finished(text: "done", usage: .dollars(Self.oneRequestUSD + Self.oneRequestUSD))])
            #expect(gate.charged.count == 2)
        }
    }

    @Test func theAPIBrainTurnsAProposalIntoAnEventBeforeFinishing() async throws {
        try await Self.withProject { project in
            let http = FakeHTTP([
                .reply(Responses.toolUse("propose_session_reply", .object(["sessionId": .string("s1"), "text": .string("hi")]))),
            ])
            let all = await events(of: Self.brain(http).turn(Self.turn(project)))
            #expect(all.dropLast().last == .proposal(Self.reply))
            #expect(all == [
                .proposal(Self.reply), .finished(text: SupervisorAgent.replyProposalText, usage: .dollars(Self.oneRequestUSD)),
            ])
        }
    }

    @Test func aRefusedRunIsAFailedEventNotACrash() async throws {
        try await Self.withProject { project in
            let http = FakeHTTP()
            let overBudget = Self.turn(project, gate: BrainGate(refusal: "the supervisor is stopped for this period"))
            #expect(await events(of: Self.brain(http).turn(overBudget)) == [.failed(.budget("the supervisor is stopped for this period"))])
            #expect(http.requests.isEmpty)
        }
    }

    @Test func anIdeasTurnHandsOverTheSubmittedIdeasThenFinishes() async throws {
        try await Self.withProject { project in
            let http = FakeHTTP([.reply(Responses.ideas([Responses.idea("Add tests")]))])
            let all = await events(of: Self.brain(http).turn(Self.turn(project, kind: .ideas)))
            let price = ModelPrice.of(SupervisorRunKind.ideas.model).cost(Self.usage(1000, 100)) * BudgetPolicy.costMargin
            #expect(all == [
                .ideas(.object(["ideas": .array([Responses.idea("Add tests")])])), .finished(text: "", usage: .dollars(price)),
            ])
        }
    }

    @Test func theAPIBrainNeverRunsWithoutAKey() async throws {
        try await Self.withProject { project in
            let http = FakeHTTP()
            let all = await events(of: Self.brain(http, keys: FakeKeys(nil)).turn(Self.turn(project)))
            #expect(all == [.failed(.missingKey)])
            #expect(http.requests.isEmpty)
        }
    }

    @Test func anAPIErrorIsAFailedEventThatKeepsWhatTheAPISaid() async throws {
        try await Self.withProject { project in
            let all = await events(of: Self.brain(FakeHTTP([.reply(Responses.error(429))])).turn(Self.turn(project)))
            #expect(all == [.failed(.api(.rateLimited))])
        }
    }

    @Test func everyAgentErrorHasItsFailure() {
        #expect(BrainFailure(SupervisorAgentError.missingAPIKey) == .missingKey)
        #expect(BrainFailure(SupervisorAgentError.refused("no")) == .budget("no"))
        #expect(BrainFailure(SupervisorAgentError.runCap) == .runCap)
        #expect(BrainFailure(SupervisorAgentError.api(.keyRejected)) == .api(.keyRejected))
        #expect(BrainFailure(SupervisorAgentError.noAnswer("empty")) == .noAnswer("empty"))
    }

    @Test func cancellingAThreadStopsItsTurnAfterItsRequestIsSettled() async throws {
        try await Self.withProject { project in
            let http = HangingHTTP()
            let brain = Self.brain(http)
            let gate = BrainGate()
            let stream = brain.turn(Self.turn(project, gate: gate))
            #expect(await eventually { http.started })
            #expect(brain.threadsInFlight == [.project(project.root.path)])
            await brain.cancel(thread: .global)
            #expect(!http.cancelled)
            await brain.cancel(thread: .project(project.root.path))
            // The request was cut: it may have been billed, so it ends as a transport failure,
            // and the failure arrives only after the gate settled it at its worst case.
            var charged: [[Double]] = []
            var all: [BrainEvent] = []
            for await event in stream {
                all.append(event)
                charged.append(gate.charged)
            }
            #expect(all == [.failed(.api(.transport))])
            #expect(http.cancelled)
            #expect(charged == [gate.reserved] && gate.reserved.count == 1 && gate.reserved[0] > 0)
            #expect(brain.threadsInFlight.isEmpty)
        }
    }

    @Test func oneBrainServesManyThreadsAndForgetsATurnThatEnded() async throws {
        try await Self.withProject { project in
            let http = FakeHTTP(hold: true)
            let brain = Self.brain(http)
            let first = Self.turn(project)
            let second = BrainTurn(
                thread: .global, kind: .chat, origin: .onDemand, prompt: first.prompt, tools: ToolContext(kind: .chat),
                gate: BrainGate().gate)
            let streams = [brain.turn(first), brain.turn(second)]
            #expect(await eventually { http.held == 2 })
            #expect(brain.threadsInFlight == [.project(project.root.path), .global])
            http.release(2)
            for stream in streams {
                #expect(await events(of: stream).count == 1)
            }
            #expect(brain.threadsInFlight.isEmpty)
            // Cancelling a thread with nothing in flight does nothing.
            await brain.cancel(thread: .global)
            http.release()
            #expect(await events(of: brain.turn(first)) == [.finished(text: "default answer", usage: .dollars(Self.oneRequestUSD))])
        }
    }

    @Test func aTurnThatEndedDoesNotForgetTheNewerTurnOfItsThread() async throws {
        try await Self.withProject { project in
            let http = FakeHTTP(hold: true)
            let brain = Self.brain(http)
            let older = brain.turn(Self.turn(project))
            #expect(await eventually { http.held == 1 })
            let newer = brain.turn(Self.turn(project))
            #expect(await eventually { http.held == 2 })
            http.release(1)
            #expect(await events(of: older).count == 1)
            // The newer turn is still the one `cancel` reaches.
            #expect(brain.threadsInFlight == [.project(project.root.path)])
            http.release(1)
            #expect(await events(of: newer).count == 1)
            #expect(brain.threadsInFlight.isEmpty)
        }
    }

    @Test func aTurnNobodyListensToIsStoppedAndStillSettled() async throws {
        try await Self.withProject { project in
            let http = HangingHTTP()
            let brain = Self.brain(http)
            let gate = BrainGate()
            let listener = Task { await events(of: brain.turn(Self.turn(project, gate: gate))) }
            #expect(await eventually { http.started })
            listener.cancel()
            #expect(await eventually { http.cancelled })
            _ = await listener.value
            #expect(await eventually { gate.charged == gate.reserved && gate.charged.count == 1 })
            #expect(await eventually { brain.threadsInFlight.isEmpty })
        }
    }

    // MARK: - Turns and tasks

    @Test func aTurnIsTheTaskTheAgentRuns() async throws {
        try await Self.withProject { project in
            let turn = Self.turn(project)
            let task = SupervisorTask(turn)
            #expect(task.kind == .chat && task.system == "s" && task.user == "u" && task.fence.nonce == "brainnonce")
            #expect(task.files?.root == turn.tools.files?.root)
            #expect(task.projectPath == project.root.path && task.sessions.map(\.id) == ["s1"])
            #expect(task.allowsProposals && task.isProjectThread && !task.allowsPanelProposals)
            let back = BrainTurn(task, thread: .global, origin: .scheduled, gate: BrainGate().gate)
            #expect(back.thread == .global && back.origin == .scheduled && back.kind == .chat)
            #expect(back.prompt.system == "s" && back.prompt.user == "u" && back.prompt.fence.nonce == "brainnonce")
            let offered = SupervisorTools.registry.offered(in: back.tools).map(\.name)
            #expect(offered == SupervisorTools.registry.offered(in: turn.tools).map(\.name))
            #expect(offered.contains("propose_session_reply"))
        }
    }

    @Test func aTurnCarriesEverythingATaskGivesItsTools() async throws {
        try await Self.withProject { project in
            let idea = SupervisorIdea(
                id: UUID(), projectPath: project.root.path, kind: .idea, title: "t", rationale: "r", proposedPrompt: nil,
                businessLogic: false, status: .new, createdAt: Date())
            var task = SupervisorTask(
                kind: .chat, system: "s", user: "u", files: nil, fence: Self.fence, projectPath: project.root.path,
                ideas: [idea], allowsProposals: false, allowsPanelProposals: true, projects: [project.info])
            task.home = "/home/someone"
            task.project = { _ in .ambiguous }
            task.reads = SupervisorSelfReads(summary: { path in
                ProjectSummary(projectPath: path, generatedAt: Date(timeIntervalSince1970: 0), headSha: nil, body: "b")
            })
            task.git = HardenedSupervisorGit(runner: SupervisorFakeGit(), tools: .fake)
            task.reads.board = { path in
                let goal = Goal(id: UUID(), title: path ?? "every project", projectPath: path, status: .active, follows: false, createdAt: Date())
                return [GoalWithSteps(goal: goal, steps: [])]
            }
            task.reads.catalog = { agent in
                SessionCatalog(sessionId: agent.rawValue, commands: [], agents: [], models: [], modes: [.plan], mcp: [])
            }
            task.reads.notes = { path in
                [SupervisorNote(id: UUID(), projectPath: path ?? "", text: "n", createdAt: Date(), kind: .decision, scope: .global)]
            }
            let again = SupervisorTask(BrainTurn(task, thread: .doctor, origin: .onDemand, gate: BrainGate().gate))
            #expect(await again.reads.board(nil).map(\.goal.title) == ["every project"])
            #expect(await again.reads.catalog(.codex)?.sessionId == "codex")
            #expect(await again.reads.notes(nil).map(\.kind) == [.decision])
            #expect(again.ideas == [idea] && again.projects == [project.info] && again.home == "/home/someone")
            #expect(!again.allowsProposals && again.allowsPanelProposals && !again.isProjectThread && again.files == nil)
            #expect(again.git != nil)
            #expect(await again.reads.summary("/p")?.body == "b")
            if case .ambiguous = again.project("x") {} else { Issue.record("the project lookup was lost") }
        }
    }

    @Test func aTurnsOriginPicksTheModelAndCapOfItsRun() async throws {
        try await Self.withProject { project in
            let chat = Self.turn(project, kind: .ideas)
            #expect(SupervisorTask(chat).origin == .onDemand && SupervisorTask(chat).model == "claude-sonnet-5-5")
            let scheduled = BrainTurn(
                thread: chat.thread, kind: .ideas, origin: .scheduled, prompt: chat.prompt, tools: chat.tools, gate: chat.gate)
            let task = SupervisorTask(scheduled)
            #expect(task.origin == .scheduled && task.model == "claude-haiku-5-5" && task.runCapUSD == 0.30)
            // The request the brain sends for it names that model.
            let http = FakeHTTP([.reply(Responses.ideas([Responses.idea("Add tests")]))])
            _ = await events(of: Self.brain(http).turn(scheduled))
            #expect(http.requests.first?.json["model"]?.stringValue == "claude-haiku-5-5")
        }
    }

    @Test func aThreadKeyNamesTheGlobalThreadOrAProject() {
        #expect(ThreadKey(projectPath: ThreadMessage.globalThread) == .global)
        #expect(ThreadKey(projectPath: "/tmp/demo") == .project("/tmp/demo"))
        #expect(ThreadKey.project("/a") != ThreadKey.project("/b") && ThreadKey.doctor != ThreadKey.global)
    }

    // MARK: - Events into an answer

    static func stream(_ events: [BrainEvent]) -> AsyncStream<BrainEvent> {
        AsyncStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish()
        }
    }

    @Test func eventsFoldIntoTheAnswerTheServiceStores() async {
        let done = BrainEvent.finished(text: "ok", usage: .dollars(0))
        #expect(await BrainEvent.answer(of: Self.stream([done])) == .success(.text("ok")))
        let streamed: [BrainEvent] = [.textDelta("o"), .activity(toolName: "git_log", state: .running), .textDelta("k"), done]
        #expect(await BrainEvent.answer(of: Self.stream(streamed)) == .success(.text("ok")))
        #expect(await BrainEvent.answer(of: Self.stream([.proposal(Self.reply), done])) == .success(.text("ok", action: Self.reply)))
        let ideas = JSONValue.object(["ideas": .array([])])
        #expect(await BrainEvent.answer(of: Self.stream([.ideas(ideas), .finished(text: "", usage: .dollars(0))])) == .success(.ideas(ideas)))
        #expect(await BrainEvent.answer(of: Self.stream([.failed(.runCap)])) == .failure(.runCap))
    }

    @Test func onlyTheFirstProposalOfATurnIsKeptAndAnUnknownOneNever() async {
        let done = BrainEvent.finished(text: "ok", usage: .dollars(0))
        let second = ThreadAction.saveNote(projectPath: "/p", text: "n")
        #expect(await BrainEvent.answer(of: Self.stream([.proposal(Self.reply), .proposal(second), done])) == .success(.text("ok", action: Self.reply)))
        #expect(await BrainEvent.answer(of: Self.stream([.proposal(.unknown), done])) == .success(.text("ok")))
        #expect(await BrainEvent.answer(of: Self.stream([.proposal(.unknown), .proposal(second), done])) == .success(.text("ok", action: second)))
    }

    @Test func aStreamThatEndsWithoutAnAnswerIsAFailure() async {
        #expect(await BrainEvent.answer(of: Self.stream([])) == .failure(.noAnswer(BrainEvent.stoppedEarly)))
        #expect(await BrainEvent.answer(of: Self.stream([.textDelta("half"), .proposal(Self.reply)])) == .failure(.noAnswer(BrainEvent.stoppedEarly)))
        // Nothing after the answer counts.
        let late: [BrainEvent] = [.finished(text: "ok", usage: .dollars(0)), .failed(.runCap)]
        #expect(await BrainEvent.answer(of: Self.stream(late)) == .success(.text("ok")))
    }

    // MARK: - Contracts beside the seam

    @Test func aConfigWithoutABrainIsAPIOnly() throws {
        #expect(try JSONDecoder().decode(SupervisorConfig.self, from: Data("{}".utf8)).brain == .apiOnly)
        #expect(SupervisorConfig.standard.brain == .apiOnly)
        let hybrid = try JSONDecoder().decode(SupervisorConfig.self, from: Data(#"{"brain":"hybrid"}"#.utf8))
        #expect(hybrid.brain == .hybrid)
        #expect(try JSONDecoder().decode(SupervisorConfig.self, from: JSONEncoder().encode(hybrid)) == hybrid)
        #expect(hybrid != .standard)
        // A choice this version does not know is the API key, never a brain nobody chose.
        #expect(try JSONDecoder().decode(SupervisorConfig.self, from: Data(#"{"brain":"fromTheFuture"}"#.utf8)).brain == .apiOnly)
        #expect(SupervisorConfig(enabled: true, monthlyCapUSD: 200, warnUSD: 160, hardStopUSD: 190, billingDay: 1).brain == .apiOnly)
    }

    @Test func theAssistantGroupsExistAndOfferTheirTools() {
        // Plan (A2), memory (A4) and follow (A12) have their tools; delegation's switch is on (A6).
        let delegation = SupervisorToolGroup.delegation
        #expect(delegation.name == "delegation")
        #expect(!SupervisorToolGroup.plan.tools.isEmpty && !SupervisorToolGroup.follow.tools.isEmpty)
        #expect(!delegation.tools.isEmpty && !delegation.guidance.isEmpty && delegation.guidanceTools.isEmpty)
        #expect(SupervisorToolGroup.memory.name == "memory" && !SupervisorToolGroup.memory.tools.isEmpty)
        #expect(SupervisorTools.groups.suffix(4).map(\.name) == ["plan", "delegation", "memory", "follow"])
    }

    @Test func everyNewActionHasWordsAndASizeOfItsOwn() throws {
        let brief = try #require(SessionBrief(
            title: "Build", prompt: "Do it.", workflow: .implement, agent: nil, model: "sonnet", effort: "high", mode: .plan,
            isolation: .worktree, stepId: nil))
        let draft = PlanDraft(
            goalId: nil, goalTitle: "Goal", projectPath: "/p",
            steps: [DraftStep(title: "One", note: "note", workflow: .plan), DraftStep(title: "Two", workflow: .free)],
            baseRevision: nil)
        let grant = try #require(GrantDraft(scope: .controlOwnSessions, projectPath: "/p", durationSeconds: 60))
        #expect(SupervisorAgent.defaultText(for: .savePlan(draft)) == SupervisorAgent.planProposalText)
        #expect(SupervisorAgent.defaultText(for: .startBrief(brief)) == SupervisorAgent.proposalText)
        #expect(SupervisorAgent.defaultText(for: .startBriefs([brief])) == SupervisorAgent.batchProposalText)
        #expect(SupervisorAgent.defaultText(for: .retireNote(noteId: UUID(), reason: "r", replacement: nil)) == SupervisorAgent.retireNoteProposalText)
        #expect(SupervisorAgent.defaultText(for: .giveGrant(grant)) == SupervisorAgent.grantProposalText)
        let texts = [
            SupervisorAgent.planProposalText, SupervisorAgent.batchProposalText, SupervisorAgent.retireNoteProposalText,
            SupervisorAgent.grantProposalText,
        ]
        #expect(Set(texts).count == 4 && texts.allSatisfy { !$0.isEmpty })

        let bytes = SupervisorService.actionBytes
        let one = 5 + 6 + 6 + 4 + SupervisorService.briefOverheadBytes
        #expect(bytes(.startBrief(brief)) == one)
        #expect(bytes(.startBriefs([brief, brief])) == 2 * one)
        let bare = try #require(SessionBrief(
            title: "Build", prompt: "Do it.", workflow: .free, agent: nil, model: nil, effort: nil, mode: .rules,
            isolation: .sameCheckout, stepId: nil))
        #expect(bytes(.startBrief(bare)) == 5 + 6 + SupervisorService.briefOverheadBytes)
        #expect(bytes(.savePlan(draft)) == 4 + 2 + (3 + 4) + 3 + 2 * SupervisorService.stepOverheadBytes)
        let linked = PlanDraft(
            goalId: nil, goalTitle: "Goal", projectPath: nil,
            steps: [DraftStep(title: "One", workflow: .plan), DraftStep(title: "Two", workflow: .free, dependsOn: [0])],
            baseRevision: nil)
        #expect(bytes(.savePlan(linked)) == 4 + 3 + 3 + SupervisorService.dependencyBytes + 2 * SupervisorService.stepOverheadBytes)
        // The estimate is never under what a step really takes on the wire.
        let widest = DraftStep(
            stepId: UUID(), title: "t", note: nil, workflow: .brainstorm, dependsOn: Array(0..<BoardLimits.steps).filter { $0 != 39 })
        let wire = try JSONEncoder().encode(widest).count
        #expect(wire <= 1 + widest.dependsOn.count * SupervisorService.dependencyBytes + SupervisorService.stepOverheadBytes)
        #expect(bytes(.saveNote(projectPath: "/p", text: "four", kind: .decision, reason: "why", scope: .global)) == 2 + 4 + 3)
        #expect(bytes(.savePlan(PlanDraft(goalId: nil, goalTitle: "Goal", projectPath: nil, steps: [], baseRevision: nil))) == 4)
        #expect(bytes(.retireNote(noteId: UUID(), reason: "why", replacement: "new")) == 3 + 3 + 64)
        #expect(bytes(.retireNote(noteId: UUID(), reason: "why", replacement: nil)) == 3 + 64)
        #expect(bytes(.giveGrant(grant)) == 2 + SupervisorService.briefOverheadBytes)
    }
}

/// The service reads a brain's events and nothing else: whatever brain answers, the thread,
/// the ideas and the errors come out as they did from the agent's answer.
@Suite(.timeLimit(.minutes(1))) struct SupervisorBrainSeamTests {
    static let reply = ThreadAction.replyToSession(sessionId: "s1", text: "hi")

    /// A service whose runs are answered by `brain`; the HTTP fake fails the test if used.
    static func withSeam(
        _ brain: ScriptedBrain, _ body: (SupervisorService, TempProject, FakeHTTP, OutboxRecorder) async throws -> Void
    ) async throws {
        let project = try TempProject()
        defer { project.cleanup() }
        let http = FakeHTTP()
        let listed = [project.info]
        let service = SupervisorService(
            store: try Store(path: ":memory:"), keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1),
            projects: { listed }, timeline: { _ in [] }, runner: SupervisorFakeGit(), git: .fake, http: http, clock: { Date() },
            calendar: TestCalendar.utc, log: { _ in }, home: "/home/someone", brain: brain)
        let recorder = OutboxRecorder()
        defer { recorder.stop() }
        try await body(service, project, http, recorder)
        #expect(http.requests.isEmpty)
    }

    @Test func aProjectChatIsAnsweredByWhateverBrainTheServiceHolds() async throws {
        let brain = ScriptedBrain(events: [
            .textDelta("Send"), .activity(toolName: "list_sessions", state: .finished), .proposal(Self.reply),
            .finished(text: "Send this.", usage: .dollars(0)),
        ])
        try await Self.withSeam(brain) { service, project, _, recorder in
            let path = project.root.path
            _ = await service.handle(.openProject(projectPath: path), client: recorder.outbox)
            #expect(await service.handle(.sendThreadMessage(projectPath: path, text: "What next?", ideaId: nil), client: recorder.outbox).isEmpty)
            await service.waitForRuns()
            await recorder.waitFor { $0.contains { $0.threadValue?.role == .supervisor } }
            let answer = try #require(recorder.messages.compactMap(\.threadValue).last)
            #expect(answer.body == "Send this." && answer.action == Self.reply && answer.role == .supervisor)
            let turn = try #require(brain.turns.withLock { $0 }.first)
            #expect(turn.thread == .project(path) && turn.kind == .chat && turn.origin == .onDemand)
            #expect(turn.prompt.user.contains("What next?") && turn.prompt.system.contains(turn.prompt.fence.nonce))
            #expect(turn.tools.allowsProposals && turn.tools.isProjectThread && turn.tools.projectPath == path)
            #expect(turn.tools.git != nil && turn.tools.home == "/home/someone")
            #expect(brain.turns.withLock { $0.count } == 1)
        }
    }

    @Test func aSummaryAndIdeasComeFromTheBrainToo() async throws {
        let idea = Responses.idea("Add tests for the parser")
        let brain = ScriptedBrain(events: [.ideas(.object(["ideas": .array([idea])])), .finished(text: "The summary.", usage: .dollars(0))])
        try await Self.withSeam(brain) { service, project, _, recorder in
            let path = project.root.path
            _ = await service.handle(.openProject(projectPath: path), client: recorder.outbox)
            _ = await service.handle(.requestIdeas(projectPath: path), client: recorder.outbox)
            await service.waitForRuns()
            await recorder.waitFor { $0.contains { $0.ideaValue != nil } }
            #expect(recorder.messages.compactMap(\.ideaValue).map(\.title) == ["Add tests for the parser"])
            #expect(brain.turns.withLock { $0.map(\.kind) } == [.ideas])
        }
        let summary = ScriptedBrain(events: [.finished(text: "The summary.", usage: .dollars(0))])
        try await Self.withSeam(summary) { service, project, _, recorder in
            let path = project.root.path
            _ = await service.handle(.openProject(projectPath: path), client: recorder.outbox)
            #expect(await service.digest(projectPath: path) == nil)
            await service.waitForRuns()
            await recorder.waitFor { $0.contains { $0.summaryValue != nil } }
            #expect(recorder.messages.compactMap(\.summaryValue).map(\.body) == ["The summary."])
            let turn = try #require(summary.turns.withLock { $0 }.first)
            #expect(turn.kind == .summary && turn.origin == .scheduled)
        }
    }

    @Test func aFailedOrSilentBrainIsAnErrorToTheClientAndNothingIsStored() async throws {
        for (events, text) in [
            ([BrainEvent.failed(.budget("the supervisor is stopped for this period"))], "supervisor: the supervisor is stopped for this period"),
            ([BrainEvent.failed(.runCap)], "supervisor: the run reached its own spending cap"),
            ([BrainEvent.failed(.missingKey)], "supervisor: no API key stored"),
            ([BrainEvent.failed(.noAnswer("empty answer"))], "supervisor: empty answer"),
            ([BrainEvent.failed(.api(.transport))], "supervisor: the API could not be reached"),
            ([BrainEvent.textDelta("half"), .proposal(Self.reply)], "supervisor: " + BrainEvent.stoppedEarly),
        ] {
            try await Self.withSeam(ScriptedBrain(events: events)) { service, project, _, recorder in
                let path = project.root.path
                _ = await service.handle(.openProject(projectPath: path), client: recorder.outbox)
                _ = await service.handle(.sendThreadMessage(projectPath: path, text: "Hello", ideaId: nil), client: recorder.outbox)
                await service.waitForRuns()
                await recorder.waitFor { $0.contains { $0.errorText != nil } }
                #expect(recorder.messages.compactMap(\.errorText) == [text])
                #expect(recorder.messages.compactMap(\.threadValue).map(\.role) == [.user])
            }
        }
    }

    @Test func theGlobalThreadIsAnsweredThroughTheSeam() async throws {
        let cleanup = ThreadAction.saveNote(projectPath: "/p", text: "n")
        let brain = ScriptedBrain(events: [.proposal(cleanup), .finished(text: "From the panel.", usage: .dollars(0))])
        try await Self.withSeam(brain) { service, _, _, recorder in
            _ = await service.handle(.openSupervisor, client: recorder.outbox)
            #expect(await service.handle(.sendSupervisorMessage(text: "Anything waiting?", context: nil), client: recorder.outbox).isEmpty)
            await service.waitForRuns()
            await recorder.waitFor { $0.contains { $0.threadValue?.role == .supervisor } }
            let answer = try #require(recorder.messages.compactMap(\.threadValue).last)
            #expect(answer.body == "From the panel." && answer.action == cleanup && answer.projectPath == ThreadMessage.globalThread)
            let turn = try #require(brain.turns.withLock { $0 }.first)
            #expect(turn.thread == .global && turn.kind == .chat && turn.origin == .onDemand)
            #expect(!turn.tools.allowsProposals && turn.tools.allowsPanelProposals && !turn.tools.isProjectThread)
        }
        // The panel's Doctor mode is a thread of its own to the brain, with the doctor's kind.
        let doctor = ScriptedBrain(events: [.finished(text: "Looks healthy.", usage: .dollars(0))])
        try await Self.withSeam(doctor) { service, _, _, recorder in
            _ = await service.handle(.openSupervisor, client: recorder.outbox)
            let context = SupervisorContext(area: .doctor, excerpt: "")
            _ = await service.handle(.sendSupervisorMessage(text: "Is my setup fine?", context: context), client: recorder.outbox)
            await service.waitForRuns()
            await recorder.waitFor { $0.contains { $0.threadValue?.role == .supervisor } }
            #expect(recorder.messages.compactMap(\.threadValue).last?.body == "Looks healthy.")
            let turn = try #require(doctor.turns.withLock { $0 }.first)
            #expect(turn.thread == .doctor && turn.kind == .doctor && turn.tools.kind == .doctor)
        }
        let failing = ScriptedBrain(events: [.failed(.runCap)])
        try await Self.withSeam(failing) { service, _, _, recorder in
            _ = await service.handle(.openSupervisor, client: recorder.outbox)
            _ = await service.handle(.sendSupervisorMessage(text: "Anything waiting?", context: nil), client: recorder.outbox)
            await service.waitForRuns()
            await recorder.waitFor { $0.contains { $0.errorText != nil } }
            #expect(recorder.messages.compactMap(\.errorText) == ["supervisor: the run reached its own spending cap"])
        }
    }

    @Test func everyTurnCarriesItsOwnRunsSpendGate() async throws {
        let brain = ScriptedBrain(events: [.finished(text: "ok", usage: .dollars(0))])
        try await Self.withSeam(brain) { service, project, _, _ in
            #expect(await service.digest(projectPath: project.root.path) == nil)
            await service.waitForRuns()
            let gate = try #require(brain.turns.withLock { $0 }.first).gate
            // The gate is the ledger's: a reservation within the budget is admitted and then counted.
            #expect(await gate.reserve(0.10) == nil)
            await gate.settle(0.10, 0.07, SupervisorUsage())
            #expect(abs(await service.budgetSnapshot().spentUSD - 0.07) < 1e-9)
        }
    }

    @Test func theServiceStopsATurnOnlyByAskingItsBrain() async throws {
        let brain = ScriptedBrain(events: [])
        try await Self.withSeam(brain) { service, project, _, _ in
            await service.stopTurn(thread: .project(project.root.path))
            await service.stopTurn(thread: .global)
            #expect(brain.cancelled.withLock { $0 } == [.project(project.root.path), .global])
        }
    }

    /// The real brain, a request that hangs: the stop reaches it, and the run is finished only
    /// after the cut request was settled at its worst case.
    @Test func aStoppedRunFinishesAfterItsRequestIsSettled() async throws {
        let http = HangingHTTP()
        let project = try TempProject()
        defer { project.cleanup() }
        let listed = [project.info]
        let store = try Store(path: ":memory:")
        let service = SupervisorService(
            store: store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1), projects: { listed },
            timeline: { _ in [] }, runner: SupervisorFakeGit(), git: .fake, http: http, clock: { Date() }, calendar: TestCalendar.utc,
            log: { _ in })
        let recorder = OutboxRecorder()
        defer { recorder.stop() }
        let path = project.root.path
        _ = await service.handle(.openProject(projectPath: path), client: recorder.outbox)
        _ = await service.handle(.sendThreadMessage(projectPath: path, text: "Hello", ideaId: nil), client: recorder.outbox)
        #expect(await eventually { http.started })
        #expect(await service.budgetSnapshot().spentUSD > 0)
        let held = await service.budgetSnapshot().spentUSD
        await service.stopTurn(thread: .project(path))
        await service.waitForRuns()
        #expect(http.cancelled)
        await recorder.waitFor { $0.contains { $0.errorText != nil } }
        #expect(recorder.messages.compactMap(\.errorText) == ["supervisor: the API could not be reached"])
        // The cut request may have been billed: its whole reservation stays spent.
        #expect(abs(await service.budgetSnapshot().spentUSD - held) < 1e-9)
        #expect(recorder.messages.compactMap(\.projectStateValue).last?.busy == false)
    }
}

/// The run kinds and origins the assistant adds.
@Suite(.timeLimit(.minutes(1))) struct AssistantRunKindTests {
    @Test func aBriefingIsABoundedSonnetRun() {
        let kind = SupervisorRunKind.briefing
        #expect(kind.model == "claude-sonnet-5-5" && SupervisorRunKind.allowedModels.contains(kind.model))
        #expect(kind.runCapUSD == 0.50 && kind.maxRequests == 8 && kind.maxTokens == 2048)
        #expect(kind.toolBytes == 128 << 10)
        #expect(SupervisorTools.definitionBudget(kind) == 8 << 10)
        #expect(SupervisorPrompts.task(kind).contains("briefing"))
        #expect(!SupervisorRunKind.projectKinds.contains(kind))
        #expect(SupervisorRunKind.allCases.map(\.rawValue) == ["summary", "ideas", "chat", "doctor", "briefing"])
        // A briefing is offered its four read tools, never a proposing tool or a project's files.
        let files = ProjectFiles(root: URL(fileURLWithPath: NSTemporaryDirectory()))
        let context = ToolContext(kind: kind, files: files, allowsProposals: true, allowsPanelProposals: true)
        let offered = SupervisorTools.registry.offered(in: context)
        #expect(Set(offered.map(\.name)) == SupervisorTool.briefingTools && offered.allSatisfy { $0.isReadOnly && !$0.needsProject })
    }

    @Test func onlyARunTheUserAskedForPassesTheWarningLine() {
        #expect(SupervisorRunOrigin.allCases.map(\.rawValue) == ["onDemand", "scheduled", "event"])
        #expect(SupervisorRunOrigin.allCases.filter(\.isAttended) == [.onDemand])
        let config = SupervisorBudgetConfig(billingDay: 1)
        let limited = BudgetPolicy.Inputs(hasKey: true, keyRejected: false, billingStop: nil, config: config, spentUSD: 170)
        #expect(BudgetPolicy.state(limited).0 == .limited)
        #expect(BudgetPolicy.admit(limited, origin: .onDemand, reservationUSD: 1) == .admit)
        for origin in [SupervisorRunOrigin.scheduled, .event] {
            guard case .refuse = BudgetPolicy.admit(limited, origin: origin, reservationUSD: 1) else {
                Issue.record("\(origin) passed the warning line")
                continue
            }
        }
        let active = BudgetPolicy.Inputs(hasKey: true, keyRejected: false, billingStop: nil, config: config, spentUSD: 0)
        #expect(SupervisorRunOrigin.allCases.allSatisfy { BudgetPolicy.admit(active, origin: $0, reservationUSD: 1) == .admit })
    }

    @Test func aRawBriefKeepsWhatTheModelWroteUnchecked() {
        let raw = SessionBriefCheck.Input(title: "t", prompt: "p", workflow: "improvise", mode: "bypass")
        #expect(raw.mode == "bypass" && raw.workflow == "improvise")
        #expect(raw.agent == nil && raw.model == nil && raw.effort == nil && raw.isolation == nil && raw.stepId == nil)
        let full = SessionBriefCheck.Input(
            title: "t", prompt: "p", workflow: "plan", agent: "claude", model: "sonnet", effort: "high", mode: "plan",
            isolation: "worktree", stepId: "not-a-uuid")
        #expect(full != raw && full.stepId == "not-a-uuid" && full.agent == "claude" && full.isolation == "worktree")
    }

    @Test func aRunReadsItsProjectsNotesThroughTheSelfReads() async throws {
        try await withService { h in
            _ = await h.service.addNote("We release on Fridays", projectPath: h.path)
            let task = await h.service.withHostReads(
                SupervisorTask(kind: .chat, system: "s", user: "u", files: nil, fence: UntrustedFence()), projects: [h.project.info])
            #expect(await task.reads.notes(h.path).map(\.text) == ["We release on Fridays"])
            #expect(await task.reads.notes(nil).isEmpty)
            #expect(await task.reads.notes("/elsewhere").isEmpty)
            #expect(await task.reads.board(nil).isEmpty)
            #expect(await task.reads.board(h.path).isEmpty)
            #expect(await task.reads.catalog(.claude) == nil)
        }
    }
}

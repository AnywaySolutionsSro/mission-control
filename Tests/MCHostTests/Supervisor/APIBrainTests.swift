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
@Suite struct APIBrainTests {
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

    static func brain(_ http: any HTTPExchanging, gate: BrainGate = BrainGate(), keys: FakeKeys = FakeKeys()) -> APIBrain {
        APIBrain(agent: SupervisorAgent(client: AnthropicClient(http: http), keys: keys), gate: gate.gate)
    }

    static func turn(_ project: TempProject, kind: SupervisorRunKind = .chat) -> BrainTurn {
        let session = SessionInfo(id: "s1", name: "demo", projectPath: project.root.path, status: .working, lastActivity: Date(), task: nil)
        return BrainTurn(
            thread: .project(project.root.path), kind: kind, origin: .onDemand,
            prompt: BrainPrompt(system: "s", user: "u", fence: fence),
            tools: ToolContext(
                kind: kind, files: ProjectFiles(root: project.root), projectPath: project.root.path, allowsProposals: true,
                isProjectThread: true, sessions: [session]))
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
            let brain = Self.brain(FakeHTTP([.reply(Responses.text("ok"))]), gate: gate)
            let all = await events(of: brain.turn(Self.turn(project)))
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
            let all = await events(of: Self.brain(http, gate: gate).turn(Self.turn(project)))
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
            let overBudget = Self.brain(http, gate: BrainGate(refusal: "the supervisor is stopped for this period"))
            #expect(await events(of: overBudget.turn(Self.turn(project))) == [.failed(.budget("the supervisor is stopped for this period"))])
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

    @Test func cancellingAThreadStopsItsTurn() async throws {
        try await Self.withProject { project in
            let http = HangingHTTP()
            let brain = Self.brain(http)
            let stream = brain.turn(Self.turn(project))
            #expect(await eventually { http.started })
            await brain.cancel(thread: .global)
            #expect(!http.cancelled)
            await brain.cancel(thread: .project(project.root.path))
            // The request was cut: it may have been billed, so it ends as a transport failure.
            #expect(await events(of: stream) == [.failed(.api(.transport))])
            #expect(http.cancelled)
        }
    }

    @Test func aTurnNobodyListensToIsStopped() async throws {
        try await Self.withProject { project in
            let http = HangingHTTP()
            let brain = Self.brain(http)
            let listener = Task { await events(of: brain.turn(Self.turn(project))) }
            #expect(await eventually { http.started })
            listener.cancel()
            #expect(await eventually { http.cancelled })
            _ = await listener.value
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
            let back = BrainTurn(task, thread: .global, origin: .scheduled)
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
            task.git = HardenedSupervisorGit(runner: SupervisorFakeGit())
            let again = SupervisorTask(BrainTurn(task, thread: .doctor, origin: .onDemand))
            #expect(again.ideas == [idea] && again.projects == [project.info] && again.home == "/home/someone")
            #expect(!again.allowsProposals && again.allowsPanelProposals && !again.isProjectThread && again.files == nil)
            #expect(again.git != nil)
            #expect(await again.reads.summary("/p")?.body == "b")
            if case .ambiguous = again.project("x") {} else { Issue.record("the project lookup was lost") }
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

    @Test func theAssistantGroupsExistAndOfferNothingYet() {
        let groups = [SupervisorToolGroup.plan, .delegation, .memory, .follow]
        #expect(groups.map(\.name) == ["plan", "delegation", "memory", "follow"])
        #expect(groups.allSatisfy { $0.tools.isEmpty && $0.guidance.isEmpty && $0.guidanceTools.isEmpty })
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
        #expect(bytes(.savePlan(PlanDraft(goalId: nil, goalTitle: "Goal", projectPath: nil, steps: [], baseRevision: nil))) == 4)
        #expect(bytes(.retireNote(noteId: UUID(), reason: "why", replacement: "new")) == 3 + 3 + 64)
        #expect(bytes(.retireNote(noteId: UUID(), reason: "why", replacement: nil)) == 3 + 64)
        #expect(bytes(.giveGrant(grant)) == 2 + SupervisorService.briefOverheadBytes)
    }
}

/// The service reads a brain's events and nothing else: whatever brain answers, the thread,
/// the ideas and the errors come out as they did from the agent's answer.
@Suite struct SupervisorBrainSeamTests {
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
            projects: { listed }, timeline: { _ in [] }, runner: SupervisorFakeGit(), http: http, clock: { Date() },
            calendar: TestCalendar.utc, log: { _ in }, brain: { _ in brain })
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
            #expect(turn.tools.git != nil && turn.tools.home == NSHomeDirectory())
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

    @Test func theServiceGivesItsBrainTheRunsOwnSpendGate() async throws {
        let project = try TempProject()
        defer { project.cleanup() }
        let gates = SupervisorLogs.Box<[SupervisorSpendGate]>([])
        let listed = [project.info]
        let service = SupervisorService(
            store: try Store(path: ":memory:"), keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1),
            projects: { listed }, timeline: { _ in [] }, runner: SupervisorFakeGit(), http: FakeHTTP(), clock: { Date() },
            calendar: TestCalendar.utc, log: { _ in },
            brain: { gate in
                gates.withLock { $0.append(gate) }
                return ScriptedBrain(events: [.finished(text: "ok", usage: .dollars(0))])
            })
        #expect(await service.digest(projectPath: project.root.path) == nil)
        await service.waitForRuns()
        let gate = try #require(gates.withLock { $0 }.first)
        // The gate is the ledger's: a reservation within the budget is admitted and then counted.
        #expect(await gate.reserve(0.10) == nil)
        await gate.settle(0.10, 0.07, SupervisorUsage())
        #expect(abs(await service.budgetSnapshot().spentUSD - 0.07) < 1e-9)
    }
}

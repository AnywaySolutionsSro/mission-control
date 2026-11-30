import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A brain that sends its `progress` events at once, then holds each turn until it is
/// released (answering `answer`) or cancelled (failing as a stopped API turn does).
final class GateBrain: SupervisorBrain, Recording, Sendable {
    let progress: [BrainEvent]
    let answer: String
    let turns = SupervisorLogs.Box<[BrainTurn]>([])
    let cancelled = SupervisorLogs.Box<[ThreadKey]>([])
    private let open = Mutex<[ThreadKey: AsyncStream<Bool>.Continuation]>([:])
    private let waiters = Mutex<[(count: Int, continuation: CheckedContinuation<Void, Never>)]>([])

    /// Returns once `count` turns have begun (and can be released).
    func started(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let ready = waiters.withLock { waiters in
                guard turns.withLock({ $0.count }) < count else { return true }
                waiters.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    init(progress: [BrainEvent] = [], answer: String = "The whole answer.") {
        self.progress = progress
        self.answer = answer
    }

    func turn(_ input: BrainTurn) -> AsyncStream<BrainEvent> {
        // Open before it is recorded: a test that saw the turn can release it.
        let (gate, continuation) = AsyncStream<Bool>.makeStream()
        open.withLock { $0[input.thread] = continuation }
        let due = waiters.withLock { waiters in
            let count = turns.withLock { turns in
                turns.append(input)
                return turns.count
            }
            let due = waiters.filter { $0.count <= count }
            waiters.removeAll { $0.count <= count }
            return due
        }
        for waiter in due { waiter.continuation.resume() }
        let (progress, answer) = (progress, answer)
        return AsyncStream { out in
            Task {
                for event in progress { out.yield(event) }
                var released = false
                for await value in gate {
                    released = value
                    break
                }
                out.yield(released ? .finished(text: answer, usage: .dollars(0)) : .failed(.noAnswer(SupervisorAgent.stopped)))
                out.finish()
            }
        }
    }

    func cancel(thread: ThreadKey) async {
        cancelled.withLock { $0.append(thread) }
        open.withLock { $0.removeValue(forKey: thread) }?.yield(false)
    }

    func release(_ thread: ThreadKey) {
        open.withLock { $0.removeValue(forKey: thread) }?.yield(true)
    }
}

/// A service with two clients on the panel's thread and the project's: one that reads deltas, one older.
struct DraftRig {
    let service: SupervisorService
    let store: Store
    let project: TempProject
    let brain: GateBrain
    let reader = OutboxRecorder()
    let older = OutboxRecorder()
    let clock = TestDate()

    /// With `ticking`, every reading of the clock is a second later; without, it moves only when the test moves it.
    init(brain: GateBrain, projects: (@Sendable () async -> [ProjectInfo]?)? = nil, ticking: Bool = true) throws {
        project = try TempProject()
        store = try Store(path: ":memory:")
        self.brain = brain
        reader.outbox.setFeatures([.threadDeltas])
        let (clock, listed) = (clock, [project.info])
        // Every reading of the clock is a second later, so no delta waits for its pace.
        service = SupervisorService(
            store: store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1), projects: projects ?? { listed },
            timeline: { _ in [] }, runner: SupervisorFakeGit(), git: .fake, http: FakeHTTP(),
            clock: {
                if ticking { clock.advance(by: 1) }
                return clock.now
            }, calendar: TestCalendar.utc, log: { _ in }, home: "", brain: brain)
    }

    var path: String { project.root.path }

    func open() async {
        for client in [reader.outbox, older.outbox] {
            _ = await service.handle(.openSupervisor, client: client)
            _ = await service.handle(.openProject(projectPath: path), client: client)
        }
    }

    func runErrors() throws -> [String] {
        try store.rawDatabase.query("SELECT COALESCE(error, '') FROM supervisor_runs ORDER BY started_at") { try $0.text(0) }
    }

    func cleanup() {
        reader.stop()
        older.stop()
        project.cleanup()
    }
}

extension ServerMessage {
    var streamed: Bool {
        switch self {
        case .threadDelta, .threadActivity: true
        default: false
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct ThreadStreamingHostTests {
    static let progress: [BrainEvent] = [
        .restart, .textDelta("Let me "), .textDelta("look."), .activity(toolName: "read_file", state: .running),
        .activity(toolName: "read_file", state: .finished), .restart, .textDelta("Done"),
    ]

    @Test func aTypedMessageStreamsToAReaderAndTheWholeReplyFollowsUnderItsId() async throws {
        let rig = try DraftRig(brain: GateBrain(progress: Self.progress))
        defer { rig.cleanup() }
        await rig.open()
        #expect(await rig.service.handle(.sendSupervisorMessage(text: "Hi", context: nil), client: rig.reader.outbox) == [])
        let global = ThreadMessage.globalThread
        await rig.reader.waitFor { $0.contains(.threadDelta(thread: global, messageId: $0.draftId ?? UUID(), offset: 0, text: "Done")) }
        let id = try #require(rig.reader.messages.draftId)
        #expect(rig.reader.messages.filter(\.streamed) == [
            .threadDelta(thread: global, messageId: id, offset: 0, text: "Let me "),
            .threadDelta(thread: global, messageId: id, offset: 7, text: "look."),
            .threadActivity(thread: global, messageId: id, activity: .tool(name: "read_file", phase: .running)),
            .threadActivity(thread: global, messageId: id, activity: .tool(name: "read_file", phase: .finished)),
            .threadDelta(thread: global, messageId: id, offset: 0, text: "Done"),
        ])
        #expect(rig.brain.turns.withLock { $0 }.allSatisfy { $0.streams })
        rig.brain.release(.global)
        await rig.service.waitForRuns()
        let reply = try #require(rig.reader.messages.compactMap(\.threadValue).last)
        #expect(reply.id == id && reply.body == "The whole answer.")
        // The older client gets the whole reply only.
        await rig.older.waitFor { $0.contains { $0.threadValue?.id == id } }
        #expect(!rig.older.messages.contains { $0.streamed })
        #expect(await rig.service.drafts.isEmpty)
    }

    @Test func aProjectChatStreamsAndASummaryDoesNot() async throws {
        let rig = try DraftRig(brain: GateBrain(progress: [.textDelta("Hel")]))
        defer { rig.cleanup() }
        await rig.open()
        _ = await rig.service.handle(.sendThreadMessage(projectPath: rig.path, text: "Hi", ideaId: nil), client: rig.reader.outbox)
        await rig.reader.waitFor { $0.contains { if case .threadDelta(_, _, 0, "Hel") = $0 { true } else { false } } }
        rig.brain.release(.project(rig.path))
        await rig.service.waitForRuns()
        let id = try #require(rig.reader.messages.draftId)
        #expect(rig.reader.messages.compactMap(\.threadValue).last?.id == id)
        _ = await rig.service.handle(.refreshProjectSummary(projectPath: rig.path), client: rig.reader.outbox)
        await rig.brain.started(2)
        rig.brain.release(.project(rig.path))
        await rig.service.waitForRuns()
        #expect(rig.brain.turns.withLock { $0 }.map(\.streams) == [true, false])
        #expect(rig.reader.messages.filter(\.streamed).count == 1)
    }

    /// One `ended` activity of `thread`, for a reply no client holds (a fresh id).
    static func isEnded(_ replies: [ServerMessage], _ thread: String) -> Bool {
        guard replies.count == 1, case .threadActivity(thread, _, .ended) = replies[0] else { return false }
        return true
    }

    /// Z3 I5: a stop that finds no turn (it ended while the link was down) is answered `ended`,
    /// so the asker's panel stops waiting; a stop with a turn is answered by the turn's end.
    @Test func aStopWithNoTurnIsAnsweredEnded() async throws {
        let rig = try DraftRig(brain: GateBrain())
        defer { rig.cleanup() }
        let replies = await rig.service.handle(.stopSupervisorTurn(thread: ThreadMessage.globalThread), client: rig.reader.outbox)
        #expect(Self.isEnded(replies, ThreadMessage.globalThread))
        let (held, stopped) = (await rig.service.threadRuns, await rig.service.stoppedRuns)
        #expect(held.isEmpty && stopped.isEmpty)
    }

    @Test func stopEndsTheTurnOnceAndOnlyTheOlderRequesterIsToldOfAnError() async throws {
        for requester in [true, false] {
            let rig = try DraftRig(brain: GateBrain(progress: [.textDelta("Half")]))
            defer { rig.cleanup() }
            await rig.open()
            let client = requester ? rig.reader : rig.older
            _ = await rig.service.handle(.sendSupervisorMessage(text: "Hi", context: nil), client: client.outbox)
            await rig.brain.started(1)
            let stop = ClientMessage.stopSupervisorTurn(thread: ThreadMessage.globalThread)
            #expect(await rig.service.handle(stop, client: rig.reader.outbox) == [])
            #expect(await rig.service.handle(stop, client: rig.reader.outbox) == [])
            await rig.service.waitForRuns()
            #expect(rig.brain.cancelled.withLock { $0 } == [.global])
            let id = try #require(rig.reader.messages.draftId)
            await rig.reader.waitFor { $0.contains(.threadActivity(thread: ThreadMessage.globalThread, messageId: id, activity: .ended)) }
            #expect(rig.reader.messages.compactMap(\.errorText).isEmpty)
            if !requester {
                await rig.older.waitFor { $0.contains { $0.errorText == "supervisor: \(SupervisorService.stoppedByUser)" } }
            }
            #expect(try rig.runErrors() == [SupervisorService.stoppedByUser])
            // Nothing runs now: Stop stops nothing and says the turn is over (Z3 I5).
            #expect(Self.isEnded(await rig.service.handle(stop, client: nil), ThreadMessage.globalThread))
            let (held, stopped) = (await rig.service.threadRuns, await rig.service.stoppedRuns)
            #expect(held.isEmpty && stopped.isEmpty)
        }
    }

    @Test func aStopBeforeTheTurnBeganSpendsNothingAndNeverAsksTheBrain() async throws {
        let calls = Mutex(0)
        let gate = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let projectHolder = try TempProject()
        defer { projectHolder.cleanup() }
        let listed = [projectHolder.info]
        // The run's own listing of the projects (its second) waits until the test lets it go.
        let rig = try DraftRig(brain: GateBrain(), projects: {
            if calls.withLock({ $0 += 1; return $0 }) == 2 {
                await withCheckedContinuation { continuation in gate.withLock { $0 = continuation } }
            }
            return listed
        })
        defer { rig.cleanup() }
        _ = await rig.service.handle(.openSupervisor, client: rig.reader.outbox)
        _ = await rig.service.handle(.sendSupervisorMessage(text: "Hi", context: nil), client: rig.reader.outbox)
        #expect(await eventually { gate.withLock { $0 } != nil })
        _ = await rig.service.handle(.stopSupervisorTurn(thread: ThreadMessage.globalThread), client: rig.reader.outbox)
        gate.withLock { $0 }?.resume()
        await rig.service.waitForRuns()
        #expect(rig.brain.turns.withLock { $0 }.isEmpty)
        #expect(try rig.runErrors() == [SupervisorService.stoppedByUser])
        #expect(await rig.service.budget().spentUSD == 0)
        // It never drafted, so there is nothing to drop.
        #expect(!rig.reader.messages.contains { $0.streamed })
    }

    @Test func aProjectRunStoppedBeforeItsTurnBeganSpendsNothingAndSaysItWasStopped() async throws {
        let gate = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let armed = Mutex(false)
        let project = try TempProject()
        defer { project.cleanup() }
        let store = try Store(path: ":memory:")
        let brain = GateBrain()
        let listed = [project.info]
        let clock = TestDate()
        // The run's read of its sessions' timeline waits until the test lets it go.
        let service = SupervisorService(
            store: store, keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1), projects: { listed },
            timeline: { _ in
                if armed.withLock({ armed in defer { armed = false }; return armed }) {
                    await withCheckedContinuation { continuation in gate.withLock { $0 = continuation } }
                }
                return []
            }, runner: SupervisorFakeGit(), git: .fake, http: FakeHTTP(), clock: { clock.now }, calendar: TestCalendar.utc,
            log: { _ in }, home: "", brain: brain)
        let path = project.root.path
        armed.withLock { $0 = true }
        _ = await service.handle(.sendThreadMessage(projectPath: path, text: "Hi", ideaId: nil), client: nil)
        #expect(await eventually { gate.withLock { $0 } != nil })
        _ = await service.handle(.stopSupervisorTurn(thread: path), client: nil)
        gate.withLock { $0 }?.resume()
        await service.waitForRuns()
        #expect(brain.turns.withLock { $0 }.isEmpty)
        let errors = try store.rawDatabase.query("SELECT COALESCE(error, '') FROM supervisor_runs") { try $0.text(0) }
        #expect(errors == [SupervisorService.stoppedByUser])
        #expect(await service.budget().spentUSD == 0)
    }

    @Test func heldTextWaitsForTheOneFlushAlreadyScheduled() async throws {
        let rig = try DraftRig(brain: GateBrain(), ticking: false)
        defer { rig.cleanup() }
        await rig.open()
        await rig.service.useDraftSleep { _ in try? await Task.sleep(for: .seconds(60)) }
        let run = UUID()
        await rig.service.beginDraft(rig.path, messageId: UUID(), run: run)
        for text in ["One ", "two ", "three"] { await rig.service.progress(.textDelta(text), in: rig.path, run: run) }
        #expect(await rig.service.draftFlushes.count == 1)
        await rig.service.endDraft(rig.path, run: run, answered: true)
        #expect(await rig.service.draftFlushes.isEmpty)
    }

    @Test func stopNeverStopsAWakeOrASummary() async throws {
        let rig = try WakeRig(brain: GateBrain())
        defer { rig.project.cleanup() }
        let brain = try #require(rig.brain as? GateBrain)
        let plan = try rig.goal()
        await rig.tick()
        try rig.set(plan, .idle)
        // Not `tick()`: it would wait for the held wake.
        await rig.service.followTick()
        await brain.started(1)
        _ = await rig.service.handle(.stopSupervisorTurn(thread: rig.path), client: nil)
        #expect(brain.cancelled.withLock { $0 }.isEmpty)
        brain.release(.project(rig.path))
        await rig.service.waitForRuns()
        _ = await rig.service.handle(.refreshProjectSummary(projectPath: rig.path), client: nil)
        await brain.started(2)
        _ = await rig.service.handle(.stopSupervisorTurn(thread: rig.path), client: nil)
        #expect(brain.cancelled.withLock { $0 }.isEmpty)
        brain.release(.project(rig.path))
        await rig.service.waitForRuns()
        #expect(try rig.store.rawDatabase.query("SELECT COALESCE(error, status) FROM supervisor_runs ORDER BY started_at") {
            try $0.text(0)
        } == ["ok", "ok"])
    }

    @Test func aClientThatSubscribesAgainIsSentTheDraftAfresh() async throws {
        let rig = try DraftRig(brain: GateBrain(progress: [.textDelta("Hel")]))
        defer { rig.cleanup() }
        await rig.open()
        let global = ThreadMessage.globalThread
        _ = await rig.service.handle(.sendSupervisorMessage(text: "Hi", context: nil), client: rig.reader.outbox)
        await rig.reader.waitFor { $0.draftId != nil }
        let id = try #require(rig.reader.messages.draftId)
        let run = try #require(await rig.service.drafts[global]?.run)
        _ = await rig.service.handle(.openSupervisor, client: rig.reader.outbox)
        await rig.service.progress(.textDelta("lo"), in: global, run: run)
        let afresh = ServerMessage.threadDelta(thread: global, messageId: id, offset: 0, text: "Hello")
        #expect(await rig.reader.waitFor { $0.filter { $0.streamed }.last == afresh })
        rig.brain.release(.global)
        await rig.service.waitForRuns()
    }

    @Test func aNewConversationStartsTheThreadAfreshOnce() async throws {
        let rig = try DraftRig(brain: GateBrain())
        defer { rig.cleanup() }
        await rig.open()
        let global = ThreadMessage.globalThread
        _ = await rig.service.handle(.sendSupervisorMessage(text: "Old question", context: nil), client: nil)
        await rig.brain.started(1)
        // Refused while the Supervisor answers.
        #expect(await rig.service.handle(.newSupervisorConversation(thread: global), client: nil)
            == [.error("the supervisor is still answering")])
        rig.brain.release(.global)
        await rig.service.waitForRuns()
        #expect(await rig.service.handle(.newSupervisorConversation(thread: global), client: nil) == [])
        await rig.reader.waitFor { $0.contains(.supervisorThread([])) }
        // Nothing said since: it does nothing.
        let count = rig.reader.messages.count
        #expect(await rig.service.handle(.newSupervisorConversation(thread: global), client: nil) == [])
        #expect(try await rig.service.globalState().isEmpty)
        _ = await rig.service.handle(.sendSupervisorMessage(text: "New question", context: nil), client: nil)
        await rig.brain.started(2)
        let prompt = try #require(rig.brain.turns.withLock { $0 }.last?.prompt.user)
        #expect(prompt.contains("New question") && !prompt.contains("Old question"))
        rig.brain.release(.global)
        await rig.service.waitForRuns()
        #expect(rig.reader.messages.count > count)
        // The old messages are kept in the store.
        #expect(try rig.store.rawDatabase.query("SELECT count(*) FROM supervisor_messages") { $0.int(0) } == [4])
    }

    @Test func aProjectsNewConversationPushesItsStateAndFailsClosed() async throws {
        let rig = try DraftRig(brain: GateBrain())
        defer { rig.cleanup() }
        await rig.open()
        #expect(await rig.service.handle(.newSupervisorConversation(thread: "/not/listed"), client: nil)
            == [.error(HostErrorText.unknownProject)])
        _ = await rig.service.handle(.sendThreadMessage(projectPath: rig.path, text: "Hi", ideaId: nil), client: nil)
        await rig.brain.started(1)
        rig.brain.release(.project(rig.path))
        await rig.service.waitForRuns()
        #expect(await rig.service.handle(.newSupervisorConversation(thread: rig.path), client: nil) == [])
        await rig.reader.waitFor { $0.contains { if case .projectState(let state) = $0 { state.thread.isEmpty } else { false } } }
        // A state that cannot be read after the start, and a store that cannot start one.
        _ = await rig.service.handle(.sendThreadMessage(projectPath: rig.path, text: "Again", ideaId: nil), client: nil)
        await rig.brain.started(2)
        rig.brain.release(.project(rig.path))
        await rig.service.waitForRuns()
        try rig.store.rawDatabase.execute("DROP TABLE supervisor_summaries")
        #expect(await rig.service.handle(.newSupervisorConversation(thread: rig.path), client: nil)
            == [.error(HostErrorText.storeFailure)])
        try rig.store.rawDatabase.execute("DROP TABLE supervisor_messages")
        #expect(await rig.service.handle(.newSupervisorConversation(thread: rig.path), client: nil)
            == [.error(HostErrorText.storeFailure)])
    }

    @Test func aGlobalThreadThatCannotBeReadAfterTheStartIsAStoreFailure() async throws {
        let rig = try DraftRig(brain: GateBrain())
        defer { rig.cleanup() }
        _ = await rig.service.handle(.sendSupervisorMessage(text: "Hi", context: nil), client: nil)
        await rig.brain.started(1)
        rig.brain.release(.global)
        await rig.service.waitForRuns()
        try rig.store.rawDatabase.execute("DROP TABLE supervisor_message_contexts")
        #expect(await rig.service.handle(.newSupervisorConversation(thread: ThreadMessage.globalThread), client: nil)
            == [.error(HostErrorText.storeFailure)])
    }

    @Test func onlyTheDraftingRunsStepsTouchItsDraft() async throws {
        let rig = try DraftRig(brain: GateBrain())
        defer { rig.cleanup() }
        await rig.open()
        let (run, other) = (UUID(), UUID())
        await rig.service.beginDraft(rig.path, messageId: UUID(), run: run)
        await rig.service.progress(.textDelta("x"), in: rig.path, run: other)
        await rig.service.progress(.finished(text: "", usage: .dollars(0)), in: rig.path, run: run)
        await rig.service.endDraft(rig.path, run: other, answered: false)
        #expect(await rig.service.drafts[rig.path]?.text == "")
        #expect(await rig.service.handleStreaming(.openSupervisor) == [.error("not a supervisor message")])
        await rig.service.endDraft(rig.path, run: run, answered: true)
        let drafts = await rig.service.drafts
        #expect(drafts.isEmpty && !rig.reader.messages.contains { $0.streamed })
    }

    @Test func theBudgetCountsTodaysUnattendedWorkFromTheLedger() async throws {
        let rig = try DraftRig(brain: GateBrain())
        defer { rig.cleanup() }
        let ledger = SupervisorStore(store: rig.store)
        let now = rig.clock.now.addingTimeInterval(10)
        for (origin, amount) in [(SupervisorRunOrigin.scheduled, 0.40), (.event, 0.10), (.event, 0.10), (.onDemand, 2.0)] {
            let run = SupervisorStore.Run(id: UUID(), projectPath: rig.path, kind: .chat, origin: origin, startedAt: now)
            try ledger.begin(run)
            try ledger.settle(run.id, reserved: 0, charged: amount, usage: SupervisorUsage())
        }
        let today = try #require(await rig.service.budget().today)
        #expect(today == UnattendedToday(scheduledUSD: 0.40, scheduledCeilingUSD: 1.50, wakes: 2, maxWakes: 24))
        try rig.store.rawDatabase.execute("DROP TABLE supervisor_runs")
        #expect(await rig.service.budget().today == nil)
    }
}

extension [ServerMessage] {
    /// The reply id the first delta was sent under.
    var draftId: UUID? {
        for message in self {
            if case .threadDelta(_, let id, _, _) = message { return id }
        }
        return nil
    }
}

/// The engine hands Stop and New conversation to the supervisor; neither needs a presence proof.
@Suite(.timeLimit(.minutes(1))) struct ThreadStreamingEngineTests {
    @Test func theEngineRoutesStopAndNewConversation() async throws {
        let rig = try SupervisorNoteEngineTests.Rig()
        defer { rig.harness.cleanup() }
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: nil))
        #expect(ThreadStreamingHostTests.isEnded(await rig.engine.handle(.stopSupervisorTurn(thread: rig.path), client: laptop), rig.path))
        #expect(await rig.engine.handle(.newSupervisorConversation(thread: "/not/listed"), client: laptop)
            .contains { $0.errorText == HostErrorText.unknownProject })
        #expect(await rig.engine.handle(.newSupervisorConversation(thread: rig.path), client: laptop) == [])
    }
}

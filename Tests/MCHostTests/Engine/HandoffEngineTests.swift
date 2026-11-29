import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A driver for hand-off tests. Its handshake binds `conversation`; a message starts a turn
/// (and ends it, unless `staysWorking`). `stop()` returns at once and the agent's `exited`
/// follows `exitDelay` later, as with a process that takes a moment to go: an engine that
/// trusted what `stop()` returns would start the terminal before the agent is gone.
final class HandoffAgent: DurableSession, @unchecked Sendable {
    static let exit = AgentExit(status: 0, signal: nil, reason: .requested, stderrTail: "")

    let events: AsyncStream<AgentEvent>
    private let continuation: AsyncStream<AgentEvent>.Continuation
    private let order: OrderLog
    private let counts = Mutex((stops: 0, histories: 0))
    var conversation: String
    /// What the driver says of its broker once it was stopped.
    var failure: BrokerFailure?
    var staysWorking = false
    /// `start` waits until `release()`.
    var holdsStart = false
    private let gate = Mutex<(entered: Bool, waiting: CheckedContinuation<Void, Never>?)>((false, nil))
    var exitDelay: Duration = .milliseconds(30)
    /// The events end without `exited`, as when the agent was let go of and not stopped.
    var endsWithoutExit = false
    var past: [TimelineItem] = []

    init(conversation: String = HandoffHarness.conversation, order: OrderLog) {
        self.conversation = conversation
        self.order = order
        (events, continuation) = AsyncStream<AgentEvent>.makeStream()
    }

    var stops: Int { counts.withLock { $0.stops } }
    var histories: Int { counts.withLock { $0.histories } }

    func emit(_ event: AgentEvent) { continuation.yield(event) }

    var startEntered: Bool { gate.withLock { $0.entered } }

    func release() {
        gate.withLock { $0.waiting }?.resume()
    }

    func start() async throws(AgentFailure) {
        if holdsStart {
            await withCheckedContinuation { waiting in gate.withLock { $0 = (true, waiting) } }
        }
        emit(.ready(AgentReady(conversationId: conversation, model: "opus", mode: .rules, cliVersion: "2.1.332", subscription: "max")))
    }

    func send(_ input: AgentInput) async throws(AgentFailure) -> SendReceipt {
        emit(.turnStarted(id: "t-1"))
        if !staysWorking { emit(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false))) }
        return .startedTurn
    }

    func cancelInput(_ clientId: UUID) async throws(AgentFailure) {}
    func interrupt() async throws(AgentFailure) {}
    func answer(_ id: AgentRequestID, with answer: ApprovalAnswer) async throws(AgentFailure) {}
    func apply(_ change: SessionSettingsChange) async throws(AgentFailure) {}
    func perform(_ command: SessionCommand) async throws(AgentFailure) -> CommandOutput { throw .unsupported("stub") }
    func searchFiles(_ query: String) async throws(AgentFailure) -> [FileMatch] { [] }

    func detach() async {}
    func checkpoint() async -> Bool { false }
    func brokerFailure() async -> BrokerFailure? { failure }
    var openRequests: [AgentRequestID] { get async { [] } }
    var answeredRequests: [AgentRequestID] { get async { [] } }

    func history() async throws(AgentFailure) -> [TimelineItem] {
        counts.withLock { $0.histories += 1 }
        return past
    }

    func stop() async -> AgentExit {
        order.note("driver.stop")
        let first = counts.withLock { counts in
            counts.stops += 1
            return counts.stops == 1
        }
        guard first else { return Self.exit }
        Task {
            try? await Task.sleep(for: exitDelay)
            if !endsWithoutExit {
                order.note("driver.exited")
                continuation.yield(.exited(Self.exit))
            }
            continuation.finish()
        }
        return Self.exit
    }
}

/// A durable transport whose broker is gone: what its agent does is not known.
private struct GoneBroker: DurableTransport {
    let gaps = AsyncStream<ClosedRange<Int64>> { $0.finish() }
    let degradation = AsyncStream<BrokerDegradation?> { $0.finish() }

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> { throw .notRunning }
    func write(_ line: Data) async throws(TransportFailure) {}
    func write(_ line: Data, id: UUID) async throws(TransportFailure) {}
    func closeInput() async {}
    func stop(grace: Duration) async -> AgentExit { HandoffAgent.exit }
    func identity() async -> ProcessIdentity? { nil }
    func replay() async -> TransportReplay? { nil }
    func position() async -> Int64 { 0 }
    func failure() async -> BrokerFailure? { .gone }
    func pin(through seq: Int64) async {}
    func checkpoint(through seq: Int64) async {}
    func detach() async {}
}

/// Where a harness's engine logs. A type of its own, so a trailing closure configures the agents.
struct LogSink {
    let write: @Sendable (String) -> Void
}

/// An engine whose agents are `HandoffAgent`s, handed out in launch order, and whose tmux
/// is a `HandoffTmux`. No agent, no tmux and no terminal app ever runs.
struct HandoffHarness {
    static let conversation = "00000000-0000-4000-8000-0000000000c1"

    let h: EngineHarness
    let tmux: HandoffTmux
    let order: OrderLog
    let agents: [HandoffAgent]
    let processes = FakeProcesses()
    var engine: HostEngine { h.engine }

    /// `agents` are made over `order`; with `brokerGone`, each runs under a broker that is lost.
    init(
        agents count: Int = 2, brokerGone: Bool = false, log: LogSink = LogSink { _ in },
        configure: ([HandoffAgent]) -> Void = { _ in }
    ) async throws {
        let order = OrderLog()
        let agents = (0..<count).map { _ in HandoffAgent(order: order) }
        configure(agents)
        let waiting = Mutex(agents)
        let next: ScriptedRuntime.Driver = { spec, makeTransport in
            if brokerGone {
                _ = makeTransport(TransportSpec(
                    executable: spec.executable, arguments: [], environment: [:], workingDirectory: spec.workingDirectory))
            }
            return waiting.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        }
        let tmux = HandoffTmux(order: order)
        var runtime: AgentRuntime?
        if brokerGone {
            let (scripted, _) = ScriptedRuntime.runtime(scripts: [:], clock: { Date() }, drivers: [.claude: next])
            runtime = AgentRuntime(makeTransport: { _ in GoneBroker() }, makeSession: scripted.makeSession, clock: scripted.clock)
        }
        h = try EngineHarness(
            respond: tmux.respond, log: log.write, timeline: DriveScripts.timeline(), codexPath: "/opt/codex/bin/codex",
            scripts: [:], drivers: [.claude: next, .codex: next], orphanProbe: processes.probe, runtime: runtime)
        (self.tmux, self.order, self.agents) = (tmux, order, agents)
        try await h.engine.start()
    }

    /// Starts a session with a first message and waits until its turn has begun and, unless
    /// the agent stays working, ended. Returns the stored session.
    func started(agent: AgentKind = .claude) async throws -> SessionInfo {
        let id = try await h.start(prompt: "Reply with the word hi", agent: agent)
        let working = agents.first?.staysWorking == true
        #expect(await eventually { await h.status(id) == (working ? .working : .idle) })
        #expect(await eventually { (try? h.store.launch(sessionId: id)?.conversationId) == Self.conversation })
        return try #require(try h.session(id))
    }

    func open(_ id: String, interrupt: Bool = false, client: ClientOutbox? = nil, proof: PresenceProof? = nil) async -> [ServerMessage] {
        await engine.handle(.openInTerminal(sessionId: id, interrupt: interrupt, proof: proof), client: client)
    }

    func comeBack(_ id: String) async -> [ServerMessage] {
        await engine.handle(.returnFromTerminal(sessionId: id))
    }

    func drive(_ id: String) -> SessionDrive? {
        (try? h.session(id))??.drive
    }

    /// What happened, without the times tmux was only asked what it has.
    var steps: [String] { order.all.filter { $0 != "tmux.list" } }
}

private func openError(_ refusal: HandoffRefusal) -> [ServerMessage] {
    [HostEngine.handoffError(refusal)]
}

private func returnError(_ refusal: HandoffRefusal) -> [ServerMessage] {
    [HostEngine.handoffError(refusal)]
}

@Suite(.timeLimit(.minutes(5))) struct HandoffEngineTests {
    // MARK: Open

    @Test func openingStopsTheDriverBeforeTmuxStarts() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        let events = await t.h.subscribe()
        #expect(await t.open(session.id) == [])
        #expect(t.steps == ["driver.stop", "driver.exited", "tmux.new-session"])
        // tmux itself was asked once more, after the agent was gone, right before the window.
        #expect(t.order.all.suffix(3) == ["driver.exited", "tmux.list", "tmux.new-session"])
        #expect(t.tmux.commands.last?.suffix(5) == ["/opt/claude/bin/claude", "--resume", HandoffHarness.conversation, "--permission-mode", "default"])
        #expect(t.tmux.windows == [session.name])
        #expect(t.drive(session.id) == .terminal)
        #expect(await t.h.status(session.id) == .idle)
        #expect(await t.engine.liveSessionIds.isEmpty)
        #expect(await events.waitFor { $0.contains { $0.updatedSession?.drive == .terminal } })
        // The window runs in the session's folder with the session's PATH, and no API key.
        let call = try #require(t.h.runner.calls.last { $0.first == "new-session" })
        #expect(call.contains(t.h.projectPath))
        #expect(call.contains("PATH=/usr/bin:/bin"))
        #expect(!call.joined(separator: " ").contains("never-passed-on"))
        events.cancel()
    }

    @Test func codexOpensByItsThreadId() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started(agent: .codex)
        #expect(await t.open(session.id) == [])
        #expect(t.tmux.commands.last?.suffix(4) == ["/opt/codex/bin/codex", "resume", "--", HandoffHarness.conversation])
        #expect(t.drive(session.id) == .terminal)
    }

    @Test func aWorkingSessionIsNotOpenedWithoutTheUsersInterrupt() async throws {
        let t = try await HandoffHarness { $0[0].staysWorking = true }
        defer { t.h.cleanup() }
        let session = try await t.started()
        #expect(await t.open(session.id) == [.error("the session is working")])
        #expect(t.agents[0].stops == 0)
        #expect(t.steps.isEmpty)
        #expect(t.drive(session.id) == .structured)
        // A session waiting on an approval is in a turn too.
        _ = await t.engine.setStatus(of: session.id, to: .waitingOnMe)
        #expect(await t.open(session.id) == openError(.working))
        // With the user's yes the turn ends, with a notice, and the terminal opens.
        let record = try t.h.pendingDecision(for: session.id)
        #expect(await t.open(session.id, interrupt: true) == [])
        #expect(t.steps == ["driver.stop", "driver.exited", "tmux.new-session"])
        #expect(t.drive(session.id) == .terminal)
        #expect(await t.h.status(session.id) == .idle)
        #expect(try t.h.decision(record.id)?.status == .expired)
        #expect(await t.h.timelineItems(session.id).last?.kind == .notice(text: HostEngine.openedInTerminalNotice))
    }

    @Test func aRemoteClientNeedsPresenceToOpen() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        let key = LaptopKey()
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: key.raw))
        let now = t.h.clock.now
        #expect(await t.open(session.id, client: laptop) == [.error(PresenceGate.Refusal.missing.message)])
        // A proof for interrupting does not open without interrupting, nor one for another session.
        let interrupting = try key.proof(.openInTerminal(sessionId: session.id, interrupt: true), at: now)
        #expect(await t.open(session.id, client: laptop, proof: interrupting) == [.error(PresenceGate.Refusal.invalid.message)])
        let other = try key.proof(.openInTerminal(sessionId: "s-other", interrupt: false), at: now)
        #expect(await t.open(session.id, client: laptop, proof: other) == [.error(PresenceGate.Refusal.invalid.message)])
        let trust = try key.proof(.trust(sessionId: session.id), at: now)
        #expect(await t.open(session.id, client: laptop, proof: trust) == [.error(PresenceGate.Refusal.invalid.message)])
        let unenrolled = ClientOutbox()
        unenrolled.setPresence(.remote(key: nil))
        #expect(await t.open(session.id, client: unenrolled) == [.error(PresenceGate.Refusal.notEnrolled.message)])
        #expect(t.agents[0].stops == 0)
        #expect(t.steps.isEmpty)
        // The right proof opens it, once.
        let proof = try key.proof(.openInTerminal(sessionId: session.id, interrupt: false), at: now)
        #expect(await t.open(session.id, client: laptop, proof: proof) == [])
        #expect(t.drive(session.id) == .terminal)
        #expect(await t.comeBack(session.id) == [])
        #expect(await t.open(session.id, client: laptop, proof: proof) == [.error(PresenceGate.Refusal.replayed.message)])
        #expect(t.drive(session.id) == .structured)
    }

    @Test(arguments: ["", String(repeating: "s", count: 129), "no-such-session", "../s", "-s", "a\u{1B}[31m", "🙂\u{301}"])
    func aSessionIdNobodyHasChangesNothing(id: String) async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        #expect(await t.open(id) == openError(.unknownSession))
        #expect(await t.comeBack(id) == returnError(.unknownSession))
        #expect(t.order.all.isEmpty)
    }

    @Test func repeatedOpensAreOneOpen() async throws {
        let t = try await HandoffHarness { $0[0].exitDelay = .milliseconds(300) }
        defer { t.h.cleanup() }
        let session = try await t.started()
        let first = Task { await t.open(session.id) }
        #expect(await eventually { await t.engine.handoffFlights[session.id] == .terminal })
        // A second press while the first is under way changes nothing and is no error.
        #expect(await t.open(session.id) == [])
        // The other direction waits its turn.
        #expect(await t.comeBack(session.id) == returnError(.busy))
        // Nothing may start an agent for the session meanwhile, whatever the store says yet.
        #expect(t.drive(session.id) == .structured)
        await #expect(throws: AgentFailure.refused(HostEngine.inTerminalCode)) { try await t.engine.refuseWhileInTerminal(session) }
        #expect(await first.value == [])
        #expect(await t.engine.handoffFlights.isEmpty)
        // Nor does one for a session already there.
        #expect(await t.open(session.id) == [])
        #expect(t.agents[0].stops == 1)
        #expect(t.tmux.commands.count == 1)
        #expect(t.h.recorder.specs.count == 1)
    }

    @Test func whatCannotBeOpenedLeavesTheAgentRunning() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        // No turn yet: the agent has no conversation a terminal could resume.
        let fresh = try await t.h.start()
        #expect(await t.open(fresh) == openError(.noConversation))
        _ = await t.engine.handle(.retire(sessionId: fresh))
        let session = try await t.started()
        let before = t.steps
        // tmux cannot say what it has.
        t.tmux.set { $0.failing = ["list-sessions"] }
        #expect(await t.open(session.id) == openError(.terminal))
        // A window is already there.
        t.tmux.set { $0.failing = []; $0.windows = [session.name] }
        #expect(await t.open(session.id) == openError(.alreadyOpen))
        t.tmux.set { $0.windows = [] }
        // The store cannot say where the session runs.
        try t.h.store.rawDatabase.execute("ALTER TABLE sessions RENAME COLUMN working_directory TO moved")
        #expect(await t.open(session.id) == openError(.launch))
        try t.h.store.rawDatabase.execute("ALTER TABLE sessions RENAME COLUMN moved TO working_directory")
        // Another session stores the same conversation: it is nobody's to hand over.
        let twin = try t.h.addSession(id: "twin", status: .idle).with(drive: .structured)
        try t.h.store.upsert(twin)
        try t.h.store.setConversation(HandoffHarness.conversation, sessionId: "twin")
        #expect(await t.open("twin") == openError(.noConversation))
        try t.h.store.removeSession(id: "twin")
        // A session no driver runs.
        try t.h.addSession(id: "old", status: .idle)
        #expect(await t.open("old") == openError(.notDriven))
        #expect(t.agents[1].stops == 0)
        #expect(t.steps == before)
        #expect(await t.engine.liveSessionIds == [session.id])
        #expect(t.drive(session.id) == .structured)
    }

    @Test func aStoreThatFailsHandsNothingOver() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        try t.h.store.rawDatabase.execute("ALTER TABLE sessions RENAME TO gone")
        #expect(await t.open(session.id) == openError(.store))
        #expect(await t.comeBack(session.id) == returnError(.store))
        // The tick leaves terminals alone when it cannot read the sessions.
        await t.engine.reconcileTerminals(live: [])
        try t.h.store.rawDatabase.execute("ALTER TABLE gone RENAME TO sessions")
        // The session's conversation cannot be read.
        try t.h.store.rawDatabase.execute("ALTER TABLE sessions RENAME COLUMN conversation_id TO moved")
        #expect(await t.open(session.id) == openError(.store))
        #expect(t.agents[0].stops == 0)
        #expect(t.steps.isEmpty)
    }

    @Test func aWindowThatCannotStartLeavesTheSessionDrivenAndIdle() async throws {
        let t = try await HandoffHarness { $0[0].staysWorking = true }
        defer { t.h.cleanup() }
        let session = try await t.started()
        t.tmux.set { $0.failing = ["new-session"] }
        #expect(await t.open(session.id, interrupt: true) == openError(.terminal))
        // The agent was stopped for it: the session says so, and resumes on the next input.
        #expect(t.drive(session.id) == .structured)
        #expect(await t.h.status(session.id) == .idle)
        #expect(t.tmux.windows.isEmpty)
        #expect(await t.engine.handoffFlights.isEmpty)
        t.tmux.set { $0.failing = [] }
        _ = try await t.engine.ensureRunning(try #require(try t.h.session(session.id)))
        #expect(t.h.recorder.specs.last?.conversation == .resume(id: HandoffHarness.conversation))
    }

    @Test func aSessionEndedWhileItsWindowOpenedKeepsNoWindow() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        // The session goes while tmux starts the window.
        let store = t.h.store
        t.tmux.set { $0.onStart = { try? store.removeSession(id: session.id) } }
        #expect(await t.open(session.id) == openError(.ended))
        #expect(t.tmux.windows.isEmpty)
        #expect(t.order.all.suffix(3) == ["tmux.new-session", "tmux.kill-session", "tmux.list"])
        #expect(await t.engine.handoffProcesses.isEmpty)
    }

    @Test func aDriveThatCannotBeStoredKeepsNoWindow() async throws {
        let log = DriveLog()
        let t = try await HandoffHarness(log: LogSink(write: log.sink))
        defer { t.h.cleanup() }
        let session = try await t.started()
        // The store stops taking writes while tmux starts the window.
        let h = t.h
        t.tmux.set { $0.onStart = { try? h.breakTable("sessions"); try? h.breakUpdates("sessions") } }
        #expect(await t.open(session.id) == openError(.store))
        #expect(t.tmux.windows.isEmpty)
        #expect(await t.engine.handoffProcesses.isEmpty)
        // It could not take "driven here" back either: the session reads as in a terminal
        // that has no window, nothing is started beside it, and the tick returns it.
        #expect(t.drive(session.id) == .terminal)
        #expect(log.contains("stays marked as in a terminal"))
        try h.store.rawDatabase.execute("DROP TRIGGER fail_sessions")
        try h.store.rawDatabase.execute("DROP TRIGGER fail_update_sessions")
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .structured)
    }

    @Test func aDriveThatCannotBeStoredOpensNoWindow() async throws {
        let t = try await HandoffHarness { $0[0].staysWorking = true }
        defer { t.h.cleanup() }
        let session = try await t.started()
        // Status changes still store; the drive does not.
        try t.h.store.rawDatabase.execute(
            "CREATE TRIGGER no_drive BEFORE UPDATE OF drive ON sessions WHEN NEW.drive = 'terminal' AND OLD.status = 'idle' BEGIN SELECT RAISE(ABORT, 'broken'); END")
        #expect(await t.open(session.id, interrupt: true) == openError(.store))
        #expect(!t.steps.contains("tmux.new-session"))
        #expect(t.drive(session.id) == .structured)
    }

    @Test func aSessionEndedWhileItsAgentStoppedOpensNoWindow() async throws {
        // The session goes right after its agent's exit was handled, before the open goes on.
        let afterExit = Mutex<(@Sendable () -> Void)?>(nil)
        let t = try await HandoffHarness(log: LogSink { line in
            if line.contains("exited (requested)") { afterExit.withLock { $0 }?() }
        })
        defer { t.h.cleanup() }
        let session = try await t.started()
        let store = t.h.store
        afterExit.withLock { $0 = { try? store.removeSession(id: session.id) } }
        #expect(await t.open(session.id) == openError(.ended))
        #expect(t.steps == ["driver.stop", "driver.exited"])
        #expect(t.tmux.windows.isEmpty)
    }

    @Test func aSessionRetiredDuringAnOpenKeepsNoWindow() async throws {
        let t = try await HandoffHarness { $0[0].exitDelay = .milliseconds(200) }
        defer { t.h.cleanup() }
        let session = try await t.started()
        let opening = Task { await t.open(session.id) }
        #expect(await eventually { t.agents[0].stops >= 1 })
        #expect(await t.engine.handle(.retire(sessionId: session.id)) == [])
        #expect(await opening.value == openError(.ended))
        #expect(t.tmux.windows.isEmpty)
        #expect(await t.h.sessions().isEmpty)
    }

    // MARK: Proof of exit

    @Test func anAgentNotSeenToExitOpensNoTerminal() async throws {
        let log = DriveLog()
        let t = try await HandoffHarness(log: LogSink(write: log.sink)) { $0[0].endsWithoutExit = true }
        defer { t.h.cleanup() }
        let session = try await t.started()
        let record = try t.h.pendingDecision(for: session.id)
        // `stop()` returned an exit, and the events ended: neither proves the agent is gone.
        #expect(await t.open(session.id) == openError(.notStopped))
        #expect(t.steps == ["driver.stop"])
        #expect(t.tmux.windows.isEmpty)
        #expect(t.drive(session.id) == .structured)
        #expect(await t.h.status(session.id) == .interrupted)
        #expect(try t.h.decision(record.id)?.status == .expired)
        #expect(await t.h.timelineItems(session.id).last?.kind == .notice(text: HostEngine.lostContactNotice))
        #expect(log.contains("was not seen to exit"))
        // Its agent may still run: nothing is started in its place, in a terminal or here.
        #expect(await t.engine.liveSessionIds.isEmpty)
        #expect(await t.open(session.id) == openError(.notStopped))
        let current = try #require(try t.h.session(session.id))
        await #expect(throws: AgentFailure.refused(HostEngine.unreachableCode)) { try await t.engine.ensureRunning(current) }
        #expect(t.h.recorder.specs.count == 1)
    }

    @Test func anAgentWhoseBrokerWasLostOpensNoTerminal() async throws {
        let t = try await HandoffHarness(brokerGone: true)
        defer { t.h.cleanup() }
        let session = try await t.started()
        // The agent's `exited` arrives, but its broker is gone: the exit says nothing.
        #expect(await t.open(session.id) == openError(.notStopped))
        #expect(t.steps == ["driver.stop", "driver.exited"])
        #expect(t.tmux.windows.isEmpty)
        #expect(await t.h.status(session.id) == .interrupted)
        #expect(await t.h.timelineItems(session.id).map(\.kind).filter { $0 == .notice(text: HostEngine.lostContactNotice) }.count == 1)
    }

    @Test func aDriverThatReportsItsBrokerLostOpensNoTerminal() async throws {
        let t = try await HandoffHarness { $0[0].failure = .gone }
        defer { t.h.cleanup() }
        let session = try await t.started()
        // `exited` was handled, but the driver says its broker was lost: the agent may run on.
        #expect(await t.open(session.id) == openError(.notStopped))
        #expect(t.steps == ["driver.stop", "driver.exited"])
        #expect(t.tmux.windows.isEmpty)
        #expect(await t.h.status(session.id) == .interrupted)
        let current = try #require(try t.h.session(session.id))
        await #expect(throws: AgentFailure.refused(HostEngine.unreachableCode)) { try await t.engine.ensureRunning(current) }
    }

    @Test func anAgentTheEngineLetGoOfIsGoneBeforeTheWindowStarts() async throws {
        let second = "00000000-0000-4000-8000-0000000000c2"
        let t = try await HandoffHarness { $0[1].exitDelay = .milliseconds(200) }
        defer { t.h.cleanup() }
        _ = try await t.started()
        // A second session's agent reports the first one's conversation: the engine lets go
        // of it from its own pump, and it takes a moment to exit.
        let id = try await t.h.start()
        #expect(await eventually { await t.h.status(id) == .errored })
        try t.h.store.setConversation(second, sessionId: id)
        #expect(await t.open(id) == [])
        #expect(t.steps.suffix(2) == ["driver.exited", "tmux.new-session"])
        #expect(t.tmux.commands.last?.contains(second) == true)
    }

    @Test func anAgentThatIsStillStartingIsWaitedForAndStopped() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        #expect(await t.open(session.id) == [])
        #expect(await t.comeBack(session.id) == [])
        // A launch is under way when the open arrives: it finishes, and its agent is stopped.
        let current = try #require(try t.h.session(session.id))
        t.agents[1].holdsStart = true
        let launch = Task { try? await t.engine.ensureRunning(current) }
        #expect(await eventually { t.agents[1].startEntered })
        let opening = Task { await t.open(session.id) }
        #expect(await eventually { await t.engine.handoffFlights[session.id] == .terminal })
        try await Task.sleep(for: .milliseconds(50))
        #expect(t.agents[1].stops == 0)
        t.agents[1].release()
        #expect(await opening.value == [])
        _ = await launch.value
        #expect(t.agents[1].stops == 1)
        #expect(t.steps.suffix(3) == ["driver.stop", "driver.exited", "tmux.new-session"])
        #expect(t.drive(session.id) == .terminal)
        #expect(await t.engine.liveSessionIds.isEmpty)
    }

    // MARK: Return

    @Test func returningKillsTheWindowBeforeAnyResume() async throws {
        let t = try await HandoffHarness { $0[1].past = [TimelineItem(id: "h-1", at: Date(timeIntervalSince1970: 1), kind: .notice(text: "from the terminal"))] }
        defer { t.h.cleanup() }
        let session = try await t.started()
        #expect(await t.open(session.id) == [])
        let events = await t.h.subscribe()
        #expect(await t.comeBack(session.id) == [])
        #expect(t.order.all.suffix(2) == ["tmux.kill-session", "tmux.list"])
        #expect(t.drive(session.id) == .structured)
        #expect(await t.h.status(session.id) == .idle)
        #expect(t.tmux.windows.isEmpty)
        #expect(await events.waitFor { $0.contains { $0.updatedSession?.drive == .structured } })
        // Nothing was started: the agent resumes on the next input.
        #expect(t.h.recorder.specs.count == 1)
        #expect(await t.engine.liveSessionIds.isEmpty)
        // A second return is a repeat.
        #expect(await t.comeBack(session.id) == [])
        // The next launch resumes the conversation and seeds what the terminal added.
        _ = try await t.engine.ensureRunning(try #require(try t.h.session(session.id)))
        #expect(t.h.recorder.specs.last?.conversation == .resume(id: HandoffHarness.conversation))
        #expect(t.agents[1].histories == 1)
        #expect(await t.h.timelineIds(session.id) == ["h-1"])
        events.cancel()
    }

    @Test func aTerminalFromBeforeARestartIsClosedByWhatItsWindowRuns() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        // The host restarted: it kept nothing in memory about the window of this session.
        let session = try t.h.addSession(id: "before", status: .idle).with(drive: .terminal)
        try t.h.store.upsert(session)
        t.tmux.set { $0.windows = [session.name]; $0.panes[session.name] = [4_242] }
        t.processes.run(4_242, startedAt: TerminalHandoffTests.started)
        #expect(await t.comeBack(session.id) == [])
        // The agent in the window ignored its end and was killed by the identity read from it.
        #expect(t.processes.killed == [4_242])
        #expect(t.drive(session.id) == .structured)
    }

    @Test func aTerminalThatWillNotCloseKeepsTheConversation() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        #expect(await t.open(session.id) == [])
        t.tmux.set { $0.killLeavesWindow = true }
        #expect(await t.comeBack(session.id) == returnError(.terminal))
        #expect(t.drive(session.id) == .terminal)
        await #expect(throws: AgentFailure.refused(HostEngine.inTerminalCode)) { try await t.engine.ensureRunning(session) }
        #expect(t.h.recorder.specs.count == 1)
    }

    @Test func returningWaitsForTheTerminalsAgentToBeGone() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        t.tmux.set { $0.panes[session.name] = [4_242] }
        t.processes.run(4_242, startedAt: TerminalHandoffTests.started)
        #expect(await t.open(session.id) == [])
        let running = [ProcessIdentity(pid: 4_242, pgid: 4_242, startedAt: TerminalHandoffTests.started)]
        #expect(await t.engine.handoffProcesses == [session.id: running])
        // The window goes, the agent in it does not, and cannot be killed.
        t.processes.set { $0.survivesKill = true }
        #expect(await t.comeBack(session.id) == returnError(.stillRunning))
        #expect(t.drive(session.id) == .terminal)
        // The tick sees no window, but the agent it ran is remembered: still no return.
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .terminal)
        // Once it is gone, the tick returns the session.
        t.processes.end(4_242)
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .structured)
        #expect(await t.engine.handoffProcesses.isEmpty)
    }

    @Test func aSessionEndedWhileItsTerminalClosedIsNotBroughtBack() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        #expect(await t.open(session.id) == [])
        let events = await t.h.subscribe()
        let store = t.h.store
        t.tmux.set { $0.onKill = { try? store.removeSession(id: session.id) } }
        #expect(await t.comeBack(session.id) == [])
        #expect(await t.h.sessions().isEmpty)
        #expect(!events.events.contains { $0.updatedSession != nil })
        events.cancel()
    }

    @Test func retireInTerminalStateKillsTheWindow() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        t.tmux.set { $0.panes[session.name] = [4_242] }
        t.processes.run(4_242, startedAt: TerminalHandoffTests.started)
        #expect(await t.open(session.id) == [])
        #expect(await t.engine.handle(.retire(sessionId: session.id)) == [])
        #expect(t.order.all.last == "tmux.kill-session")
        #expect(t.tmux.windows.isEmpty)
        #expect(await t.h.sessions().isEmpty)
        // What the engine kept about its window goes on the next tick.
        try await t.engine.reconcileSessions()
        #expect(await t.engine.handoffProcesses.isEmpty)
    }

    // MARK: The tick

    @Test func aTerminalThatEndedByItselfReturnsOnTheNextTick() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        #expect(await t.open(session.id) == [])
        // While its window lives, a tick changes nothing.
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .terminal)
        // The tick's list missed a window that tmux has when asked again: nothing changes.
        t.tmux.set { $0.listsHidingWindows = 1 }
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .terminal)
        #expect(!t.steps.contains("tmux.kill-session"))
        // The user quit the agent in the terminal: its window is gone.
        t.tmux.set { $0.windows = [] }
        let events = await t.h.subscribe()
        #expect(try await t.engine.reconcileSessions() == [])
        #expect(t.drive(session.id) == .structured)
        #expect(await t.h.status(session.id) == .idle)
        #expect(await events.waitFor { $0.contains { $0.updatedSession?.drive == .structured } })
        #expect(t.h.recorder.specs.count == 1)
        events.cancel()
    }

    @Test func aWindowForASessionOctopodDrivesIsClosed() async throws {
        let log = DriveLog()
        let t = try await HandoffHarness(log: LogSink(write: log.sink))
        defer { t.h.cleanup() }
        let session = try await t.started()
        // Something started a window with the session's name. No hand-off leaves one.
        t.tmux.set { $0.windows = [session.name] }
        // tmux cannot say when asked again: nothing is decided this tick.
        t.tmux.set { $0.failingAfterLists = 1 }
        try await t.engine.reconcileSessions()
        #expect(t.tmux.windows == [session.name])
        // The window went between the tick's list and the look at it: nothing to close.
        t.tmux.set { $0.failingAfterLists = nil; $0.listsShowingExtra = (1, session.name); $0.windows = [] }
        try await t.engine.reconcileSessions()
        #expect(!t.steps.contains("tmux.kill-session"))
        t.tmux.set { $0.windows = [session.name] }
        try await t.engine.reconcileSessions()
        #expect(t.tmux.windows.isEmpty)
        #expect(t.drive(session.id) == .structured)
        #expect(await t.engine.liveSessionIds == [session.id])
        #expect(t.agents[0].stops == 0)
        #expect(log.contains("closed a terminal window"))
        // One that will not close is tried again on the next tick, and the agent stays.
        t.tmux.set { $0.windows = [session.name]; $0.killLeavesWindow = true }
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .structured)
        #expect(log.contains("open in terminal failed"))
    }

    // MARK: The invariant, from the agent's side

    @Test func nothingStartsAnAgentWhileTheTerminalHasTheConversation() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        #expect(await t.open(session.id) == [])
        // Asked with what a caller read before the hand-off: tmux is the owner that answers.
        #expect(session.drive == .structured)
        await #expect(throws: AgentFailure.refused(HostEngine.inTerminalCode)) { try await t.engine.ensureRunning(session) }
        #expect(t.h.recorder.specs.count == 1)
        #expect(await t.engine.liveSessionIds.isEmpty)
        // A store that cannot say where the session is starts nothing either.
        #expect(await t.comeBack(session.id) == [])
        try t.h.store.rawDatabase.execute("ALTER TABLE sessions RENAME TO gone")
        await #expect(throws: AgentFailure.refused(HostEngine.storeCode)) { try await t.engine.refuseWhileInTerminal(session) }
    }

    @Test func anOrdinaryStartNeverNeedsTmux() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        // tmux cannot run at all: every call fails.
        t.tmux.set { $0.failing = ["list-sessions", "new-session", "kill-session", "list-panes"] }
        let session = try await t.started()
        #expect(await t.engine.liveSessionIds == [session.id])
        // Starting and running the agent asked tmux nothing.
        #expect(t.order.all.isEmpty)
        #expect(t.h.runner.calls.isEmpty)
        // A stopped agent starts again without it, too.
        await t.engine.stopAgent(of: session.id)
        _ = try await t.engine.ensureRunning(session)
        #expect(t.h.recorder.specs.count == 2)
        #expect(t.h.runner.calls.isEmpty)
        // Only the hand-off needs tmux, and it fails closed: the agent is left running.
        #expect(await t.open(session.id) == openError(.terminal))
        #expect(t.agents[1].stops == 0)
        #expect(t.drive(session.id) == .structured)
        #expect(await t.engine.liveSessionIds == [session.id])
    }

    @Test func aHostThatDiedMidOpenLeavesNothingToStartBeside() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        await t.engine.stopAgent(of: session.id)
        // What an open stores before it starts its window, and a host that then died.
        try t.h.store.setDrive(.terminal, sessionId: session.id)
        await #expect(throws: AgentFailure.refused(HostEngine.inTerminalCode)) { try await t.engine.ensureRunning(session) }
        // With the window it was about to start, or without: the tick returns the session
        // only once no window is there.
        t.tmux.set { $0.windows = [session.name] }
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .terminal)
        t.tmux.set { $0.windows = [] }
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .structured)
        _ = try await t.engine.ensureRunning(try #require(try t.h.session(session.id)))
        #expect(t.h.recorder.specs.last?.conversation == .resume(id: HandoffHarness.conversation))
    }

    // MARK: Sign-in in a terminal

    @Test func theSignInOpensWhereTheUserCanSeeIt() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        #expect(await t.engine.signInTerminalIsOpen(.claude) == false)
        let name = try await t.engine.openSignInTerminal(.claude)
        // On the sessions' tmux server, under a name `mc-relay` lets a laptop attach to.
        #expect(name == "login-claude")
        #expect(name.utf8.count <= 64 && name.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") })
        #expect(t.tmux.commands.last?.suffix(3) == ["/opt/claude/bin/claude", "auth", "login"])
        let call = try #require(t.h.runner.calls.last { $0.first == "new-session" })
        #expect(call.contains("BROWSER=/usr/bin/true"))
        #expect(call.contains(t.h.paths.root.path))
        #expect(!call.joined(separator: " ").contains("never-passed-on"))
        #expect(await t.engine.signInTerminalIsOpen(.claude) == true)
        // Pressed again while it is open: the same window, nothing restarted.
        #expect(try await t.engine.openSignInTerminal(.claude) == name)
        #expect(t.tmux.commands.count == 1)
        // It is no session's window: the tick leaves it alone.
        try await t.engine.reconcileSessions()
        #expect(t.tmux.windows == [name])
        #expect(await t.engine.closeSignInTerminal(.claude))
        #expect(t.tmux.windows.isEmpty)
        #expect(await t.engine.signInTerminalIsOpen(.claude) == false)
    }

    @Test func aSignInThatCannotOpenIsRefusedInFixedWords() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        await #expect(throws: HandoffRefusal.agentMissing) { try await t.engine.openSignInTerminal(.codex) }
        t.tmux.set { $0.failing = ["new-session"] }
        await #expect(throws: HandoffRefusal.terminal) { try await t.engine.openSignInTerminal(.claude) }
        #expect(t.tmux.windows.isEmpty)
        t.tmux.set { $0.failing = ["list-sessions"] }
        #expect(await t.engine.signInTerminalIsOpen(.claude) == nil)
        #expect(await t.engine.closeSignInTerminal(.claude) == false)
    }

    @Test func everyFailureIsToldInFixedWords() {
        #expect(HandoffRefusal(.stillDriven) == .stillDriven)
        #expect(HandoffRefusal(.alreadyOpen) == .alreadyOpen)
        #expect(HandoffRefusal(.noConversation) == .noConversation)
        #expect(HandoffRefusal(.agentMissing) == .agentMissing)
        #expect(HandoffRefusal(.tmux(TerminalHandoff.stillRunningCode)) == .stillRunning)
        // Whatever else tmux did, its own words are never the user's.
        for code in [TerminalHandoff.listCode, TerminalHandoff.startCode, TerminalHandoff.stillOpenCode, "\u{1B}[31mtmux's own"] {
            #expect(HandoffRefusal(.tmux(code)) == .terminal)
        }
    }

    @Test func theRegistryHandsOutTheLiveAgentsPump() throws {
        var registry = SessionRegistry()
        let task = Task {}
        try registry.insert(HandoffAgent(order: OrderLog()), pump: task, for: "a")
        #expect(registry.pump("a") == task)
        #expect(registry.pump("b") == nil)
        registry.remove("a")
        #expect(registry.pump("a") == nil)
    }
}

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
    func answer(_ id: AgentRequestID, digest: String?, with answer: ApprovalAnswer) async throws(AgentFailure) {}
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
struct GoneBroker: DurableTransport {
    /// How the broker was lost.
    var lost: BrokerFailure = .gone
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
    func failure() async -> BrokerFailure? { lost }
    func pin(through seq: Int64) async {}
    func checkpoint(through seq: Int64) async {}
    func detach() async {}
}

/// A process identity a test sets while the engine runs.
final class IdentityBox: Sendable {
    private let held = Mutex<ProcessIdentity?>(nil)
    var value: ProcessIdentity? { held.withLock { $0 } }
    func set(_ identity: ProcessIdentity?) { held.withLock { $0 = identity } }
}

/// A transport that runs nothing and names a process as its own.
struct IdentifiedTransport: AgentTransport {
    let identity: @Sendable () -> ProcessIdentity?

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> { throw .notRunning }
    func write(_ line: Data) async throws(TransportFailure) {}
    func closeInput() async {}
    func stop(grace: Duration) async -> AgentExit { HandoffAgent.exit }
    func identity() async -> ProcessIdentity? { identity() }
}

/// Where a harness's engine logs. A type of its own, so a trailing closure configures the agents.
struct LogSink {
    let write: @Sendable (String) -> Void
}

/// Where a harness's engine reads the login shell's `PATH`.
struct PathSource {
    let read: @Sendable () async -> String?
}

/// Lets its waiters through only once opened.
final class PathGate: Sendable {
    private let state = Mutex<(open: Bool, arrived: Int, waiting: [CheckedContinuation<Void, Never>])>((false, 0, []))
    var arrived: Int { state.withLock { $0.arrived } }

    func pass() async {
        await withCheckedContinuation { waiter in
            let open = state.withLock { state in
                state.arrived += 1
                if !state.open { state.waiting.append(waiter) }
                return state.open
            }
            if open { waiter.resume() }
        }
    }

    func open() {
        let waiting = state.withLock { state in
            state.open = true
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }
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
    /// What the agents' transport says its process is, with `identified`: nil records
    /// nothing, and one the process table cannot name fails the launch after `start()`.
    let transportIdentity = IdentityBox()
    var engine: HostEngine { h.engine }

    /// `agents` are made over `order`; with `brokerGone`, each runs under a broker that is lost.
    /// With `brokers`, agents run under those brokers (a fake `BrokerRuntime`).
    init(
        agents count: Int = 2, brokerGone: Bool = false, lostWith: BrokerFailure = .gone, identified: Bool = false,
        brokers: BrokerRuntime? = nil,
        tmuxSocket: TmuxSocketProbe = .assumeLive,
        log: LogSink = LogSink { _ in },
        sessionPath: PathSource = PathSource { nil }, configure: ([HandoffAgent]) -> Void = { _ in },
        before: (HandoffTmux, FakeProcesses) -> Void = { _, _ in }
    ) async throws {
        let order = OrderLog()
        let agents = (0..<count).map { _ in HandoffAgent(order: order) }
        configure(agents)
        let waiting = Mutex(agents)
        let next: ScriptedRuntime.Driver = { spec, makeTransport in
            if brokerGone || identified {
                _ = makeTransport(TransportSpec(
                    executable: spec.executable, arguments: [], environment: [:], workingDirectory: spec.workingDirectory))
            }
            return waiting.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        }
        let tmux = HandoffTmux(order: order)
        var runtime: AgentRuntime?
        if brokerGone || identified {
            let identity = transportIdentity
            let (scripted, _) = ScriptedRuntime.runtime(scripts: [:], clock: { Date() }, drivers: [.claude: next])
            runtime = AgentRuntime(
                makeTransport: { _ in
                    if brokerGone { return GoneBroker(lost: lostWith) }
                    return IdentifiedTransport(identity: { identity.value })
                },
                makeSession: scripted.makeSession, clock: scripted.clock)
        }
        if let brokers {
            let (scripted, _) = ScriptedRuntime.runtime(scripts: [:], clock: { Date() }, drivers: [.claude: next])
            runtime = scripted.brokered(by: brokers)
        }
        h = try EngineHarness(
            respond: tmux.respond, log: log.write, sessionPath: sessionPath.read, timeline: DriveScripts.timeline(), codexPath: "/opt/codex/bin/codex",
            scripts: [:], drivers: [.claude: next, .codex: next], orphanProbe: processes.probe, runtime: runtime,
            home: NSTemporaryDirectory() + "mc-handoff-home-" + UUID().uuidString, tmuxSocket: tmuxSocket)
        (self.tmux, self.order, self.agents) = (tmux, order, agents)
        before(tmux, processes)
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

func openError(_ refusal: HandoffRefusal) -> [ServerMessage] {
    [HostEngine.handoffError(refusal)]
}

func returnError(_ refusal: HandoffRefusal) -> [ServerMessage] {
    [HostEngine.handoffError(refusal)]
}

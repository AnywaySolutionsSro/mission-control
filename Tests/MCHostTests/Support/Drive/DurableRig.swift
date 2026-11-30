import Foundation
import MCCore
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A transport that stands for a broker's: it runs nothing, and says what it was made for.
/// A stop ends its stream with `exited` unless told otherwise.
final class FakeDurable: DurableTransport, @unchecked Sendable {
    let sessionId: String
    let use: BrokerRuntime.Use
    private let lock = NSLock()
    private var failed: BrokerFailure?
    private var continuation: AsyncStream<TransportEvent>.Continuation?
    var exitsOnStop = true
    /// The agent's process as the broker names it.
    var agent: ProcessIdentity? = DurableRig.process
    /// What an attach replays (only its records' numbers and times are read here).
    var journal: TransportReplay?
    private(set) var stops = 0
    let gaps: AsyncStream<ClosedRange<Int64>> = AsyncStream { $0.finish() }
    let degradation: AsyncStream<BrokerDegradation?> = AsyncStream { $0.finish() }

    init(sessionId: String, use: BrokerRuntime.Use) {
        self.sessionId = sessionId
        self.use = use
    }

    var failureValue: BrokerFailure? {
        get { lock.withLock { failed } }
        set { lock.withLock { failed = newValue } }
    }

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> {
        let (stream, continuation) = AsyncStream<TransportEvent>.makeStream()
        lock.withLock { self.continuation = continuation }
        return stream
    }

    func write(_ line: Data) async throws(TransportFailure) {}
    func write(_ line: Data, id: UUID) async throws(TransportFailure) {}
    func closeInput() async {}

    func stop(grace: Duration) async -> AgentExit {
        let (continuation, exits) = lock.withLock { () -> (AsyncStream<TransportEvent>.Continuation?, Bool) in
            stops += 1
            return (self.continuation, exitsOnStop)
        }
        if exits { continuation?.yield(.exited(StubAgent.stopped)) }
        continuation?.finish()
        return StubAgent.stopped
    }

    func identity() async -> ProcessIdentity? { lock.withLock { agent } }
    func replay() async -> TransportReplay? { lock.withLock { journal } }
    func position() async -> Int64 { 0 }
    func failure() async -> BrokerFailure? { failureValue }
    func pin(through seq: Int64) async {}
    func checkpoint(through seq: Int64) async {}
    func detach() async {}
}

/// The brokers of a test: what a scan finds, what is signalled, held and deleted.
final class FakeBrokers: @unchecked Sendable {
    private let lock = NSLock()
    private var found: [BrokerScan] = []
    private var scanCount = 0
    private var made: [FakeDurable] = []
    private var signalled: [ProcessIdentity] = []
    private var heldIds: Set<String> = []
    private var removedIds: [String] = []
    /// What `terminate` answers; a broker told to end lets go of its folder when it does.
    var terminates = true
    var endsOnTerm = true
    /// A scan after a drain finds this for the session instead.
    var afterDrain: [String: BrokerScan] = [:]
    /// A stray broker's transport does not exit on stop.
    var straysHang = false
    /// What a scan left out: folders it did not judge, or an `agents` folder it could not read.
    var unjudged: [String] = []
    var unreadable = false
    /// Whether this build's broker program is there (`BrokerRuntime.launches`).
    var launches = true
    /// The agent process the next transports name.
    var process: ProcessIdentity? = DurableRig.process
    /// Runs at each pause of a wait for a broker to let go (`BrokerRuntime.sleep`).
    var onSleep: (@Sendable () -> Void)?
    private(set) var sleeps = 0

    var entries: [BrokerScan] {
        get { lock.withLock { found } }
        set { lock.withLock { found = newValue } }
    }

    var scans: Int { lock.withLock { scanCount } }
    var transports: [FakeDurable] { lock.withLock { made } }
    var terminated: [ProcessIdentity] { lock.withLock { signalled } }
    var removed: [String] { lock.withLock { removedIds } }

    func hold(_ id: String) { lock.withLock { _ = heldIds.insert(id) } }
    func release(_ id: String) { lock.withLock { _ = heldIds.remove(id) } }

    func transport(of id: String) -> FakeDurable? {
        transports.last { $0.sessionId == id }
    }

    var runtime: BrokerRuntime {
        var runtime = BrokerRuntime(
            transport: { [self] id, _, use, _ in
                let transport = FakeDurable(sessionId: id, use: use)
                transport.exitsOnStop = !straysHang
                transport.agent = process
                lock.withLock { made.append(transport) }
                return transport
            },
            scan: { [self] in
                lock.withLock {
                    scanCount += 1
                    return BrokerScanReport(entries: found, unjudged: unjudged, unreadable: unreadable)
                }
            },
            scanSession: { [self] id in
                lock.withLock {
                    scanCount += 1
                    return found.first { $0.sessionId == id || $0 == .invalid(folder: id) }
                }
            },
            terminate: { [self] identity in
                lock.withLock {
                    signalled.append(identity)
                    guard terminates else { return false }
                    if endsOnTerm, let id = found.first(where: { $0.meta?.broker == identity })?.sessionId {
                        heldIds.remove(id)
                        if let next = afterDrain[id] { found = found.map { $0.sessionId == id ? next : $0 } }
                    }
                    return true
                }
            },
            isHeld: { [self] id in lock.withLock { heldIds.contains(id) } },
            removeFolder: { [self] id in
                lock.withLock {
                    removedIds.append(id)
                    return true
                }
            },
            sleep: { [self] _ in
                let hook = lock.withLock { () -> (@Sendable () -> Void)? in
                    sleeps += 1
                    return onSleep
                }
                hook?()
                await Task.yield()
            },
            drainLimit: .milliseconds(5), drainPoll: .milliseconds(1))
        runtime.launches = launches
        return runtime
    }

    static func meta(_ id: String, broker: ProcessIdentity = DurableRig.broker, agent: ProcessIdentity? = DurableRig.agent) -> BrokerMeta {
        BrokerMeta(
            sessionId: id, build: "1.0", protocol: 1, broker: broker, agent: agent, agentExecutable: "/opt/claude/bin/claude",
            journalVersion: 1, final: false)
    }
}

extension BrokerScan {
    var meta: BrokerMeta? {
        switch self {
        case .live(_, let meta), .incompatible(_, let meta): meta
        case .dead(_, let meta, _, _), .unreachable(_, let meta): meta
        case .invalid: nil
        }
    }
}

/// A durable driver a test scripts: on `start` it makes its transport (so the engine sees
/// a broker's), then emits its greeting (a launch) or its replay (an attach) at once, as a
/// restore queues everything before `start()` returns.
final class DurableStub: DurableSession, EventCounting, HandshakePinning, @unchecked Sendable {
    let spec: AgentLaunchSpec
    let events: AsyncStream<AgentEvent>
    private let continuation: AsyncStream<AgentEvent>.Continuation
    private let makeTransport: @Sendable (TransportSpec) -> any AgentTransport
    private let lock = NSLock()
    private var count = 0
    private var given: [(AgentRequestID, ApprovalAnswer)] = []
    private var counts = (starts: 0, stops: 0, detaches: 0, checkpoints: 0)
    private var open: [AgentRequestID] = []
    private var closed: [AgentRequestID] = []
    private(set) var transport: FakeDurable?
    lazy var greeting: [AgentEvent] = [.ready(AgentReady(conversationId: spec.sessionId, model: nil, mode: .rules, cliVersion: nil, subscription: nil))]
    var replay: [AgentEvent] = []
    var startFailure: AgentFailure?
    /// The failure the transport reports once a start failed.
    var transportFailure: BrokerFailure?
    /// The replay ends the events without `exited`: a journal read from disk with no exit.
    var endsAfterReplay = false
    /// `answer` never returns while the call lives: the host dies before the answer is
    /// written. A test lets the dead host go by cancelling the call; it then returns as if
    /// written, so that host does nothing more (a failure would make the still-running
    /// engine ask the request again, which a crashed host never does). The agent records
    /// nothing.
    var holdsAnswers = false
    /// `answer` fails with this.
    var answerRefusal: AgentFailure?
    /// `apply` fails with this.
    var applyFailure: AgentFailure?
    /// Runs when the engine asks for the open requests (once): a test emits events then.
    var onOpenRequests: (@Sendable () -> Void)?
    /// The conversation from the agent's own files; nil: none.
    var past: [TimelineItem]?
    /// Where its handshake ends in the journal (`HandshakePinning`).
    var pinned: Int64 = 2
    /// What its transport's replay holds.
    var journal: TransportReplay?
    /// How long the engine's question for the open requests takes.
    var openRequestsDelay: Duration = .milliseconds(50)

    init(spec: AgentLaunchSpec, makeTransport: @escaping @Sendable (TransportSpec) -> any AgentTransport) {
        self.spec = spec
        self.makeTransport = makeTransport
        (events, continuation) = AsyncStream<AgentEvent>.makeStream()
    }

    var emittedEvents: Int { lock.withLock { count } }
    var handshakeEnd: Int64 { pinned }
    var answers: [(AgentRequestID, ApprovalAnswer)] { lock.withLock { given } }
    var stops: Int { lock.withLock { counts.stops } }
    var detaches: Int { lock.withLock { counts.detaches } }
    var checkpoints: Int { lock.withLock { counts.checkpoints } }
    var isAttached: Bool { transport?.use == .attach }

    func setRequests(open: [AgentRequestID], answered: [AgentRequestID] = []) {
        lock.withLock {
            self.open = open
            closed = answered
        }
    }

    func emit(_ event: AgentEvent) {
        lock.withLock { count += 1 }
        continuation.yield(event)
        if case .exited = event { continuation.finish() }
    }

    /// Ends the events without `exited`, as a lost broker does.
    func lose(_ failure: BrokerFailure) {
        transport?.failureValue = failure
        continuation.finish()
    }

    func start() async throws(AgentFailure) {
        lock.withLock { counts.starts += 1 }
        transport = makeTransport(TransportSpec(
            executable: spec.executable, arguments: [], environment: [:], workingDirectory: spec.workingDirectory)) as? FakeDurable
        transport?.journal = journal
        if let startFailure {
            transport?.failureValue = transportFailure
            throw startFailure
        }
        (isAttached ? replay : greeting).forEach(emit)
        if isAttached, endsAfterReplay { lose(.gone) }
    }

    func send(_ input: AgentInput) async throws(AgentFailure) -> SendReceipt { .startedTurn }
    func cancelInput(_ clientId: UUID) async throws(AgentFailure) {}
    func interrupt() async throws(AgentFailure) {}

    func answer(_ id: AgentRequestID, digest: String?, with answer: ApprovalAnswer) async throws(AgentFailure) {
        if holdsAnswers {
            try? await Task.sleep(for: .seconds(3_600))
            return
        }
        if let answerRefusal { throw answerRefusal }
        let taken = lock.withLock { () -> Bool in
            guard open.contains(id) else { return false }
            open.removeAll { $0 == id }
            closed.append(id)
            given.append((id, answer))
            return true
        }
        guard taken else { throw .refused(ClaudeSession.unknownRequest) }
    }

    func apply(_ change: SessionSettingsChange) async throws(AgentFailure) {
        if let applyFailure { throw applyFailure }
    }

    func perform(_ command: SessionCommand) async throws(AgentFailure) -> CommandOutput { throw .unsupported("stub") }
    func searchFiles(_ query: String) async throws(AgentFailure) -> [FileMatch] { [] }
    func history() async throws(AgentFailure) -> [TimelineItem] {
        guard let past else { throw .unsupported("no history") }
        return past
    }

    func stop() async -> AgentExit {
        lock.withLock { counts.stops += 1 }
        emit(.exited(StubAgent.stopped))
        return StubAgent.stopped
    }

    func detach() async {
        lock.withLock { counts.detaches += 1 }
        continuation.finish()
    }

    func checkpoint() async -> Bool {
        lock.withLock { counts.checkpoints += 1 }
        return true
    }

    func brokerFailure() async -> BrokerFailure? { transport?.failureValue }
    var openRequests: [AgentRequestID] {
        get async {
            let hook = lock.withLock { () -> (@Sendable () -> Void)? in
                defer { onOpenRequests = nil }
                return onOpenRequests
            }
            hook?()
            // Lets the pump take what the hook emitted while the engine waits here.
            try? await Task.sleep(for: openRequestsDelay)
            return lock.withLock { open }
        }
    }
    var answeredRequests: [AgentRequestID] { lock.withLock { closed } }
}

/// The durable stubs of every session a rig's hosts start, in launch order.
final class DurablePool: @unchecked Sendable {
    private let lock = NSLock()
    private var made: [DurableStub] = []
    /// Called on each new stub before it starts: the test scripts it.
    var prepare: @Sendable (DurableStub) -> Void = { _ in }

    var all: [DurableStub] { lock.withLock { made } }
    func last(of id: String) -> DurableStub? { all.last { $0.spec.sessionId == id } }

    var driver: ScriptedRuntime.Driver {
        { [self] spec, makeTransport in
            let stub = DurableStub(spec: spec, makeTransport: makeTransport)
            prepare(stub)
            lock.withLock { made.append(stub) }
            return stub
        }
    }
}

/// Hosts that share one store and one set of brokers, so that a test can "restart the
/// host": a second `HostEngine` on the same store, its own fresh timeline. No process runs.
final class DurableRig: @unchecked Sendable {
    static let conversation = "55555555-5555-4555-8555-555555555555"
    static let ready = AgentReady(conversationId: conversation, model: nil, mode: .rules, cliVersion: nil, subscription: nil)
    static let broker = ProcessIdentity(pid: 4_300_000, pgid: 4_300_000, startedAt: Date(timeIntervalSince1970: 1_800_000_000))
    static let agent = ProcessIdentity(pid: 4_300_001, pgid: 4_300_001, startedAt: Date(timeIntervalSince1970: 1_800_000_000.5))
    /// The process the fake brokers name for their agents: no probe finds it running.
    static let process = ProcessIdentity(pid: 4_300_002, pgid: 4_300_002, startedAt: Date(timeIntervalSince1970: 1_800_000_001))

    struct Host {
        let engine: HostEngine
        let timeline: TimelineService
    }

    let base: URL
    let project: String
    let paths: HostPaths
    let store: Store
    let config: HostConfig
    let brokers = FakeBrokers()
    let agents = DurablePool()
    let poster = PostRecorder()
    let clock = TestDate()
    let killed = KillLog()
    let lines = DriveLog()
    private let ids = IdCounter()
    /// Every new session gets this id, when set (a real broker's session).
    let fixedId: String?
    /// The engine the last `host` call made, from before its start.
    let latest = Mutex<HostEngine?>(nil)

    init(sessionId: String? = nil) throws {
        fixedId = sessionId
        base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-dur-" + UUID().uuidString.prefix(8))
        let demo = base.appendingPathComponent("projects/demo")
        try FileManager.default.createDirectory(at: demo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        project = demo.path
        paths = HostPaths(root: base.appendingPathComponent("root"))
        try paths.prepare()
        store = try Store(path: ":memory:")
        config = HostConfig(
            projectRoots: [base.appendingPathComponent("projects").path],
            ntfy: NtfyConfig(server: URL(string: "https://ntfy.example.com")!, topic: "mc-topic", enabled: true),
            claudePath: "/opt/claude/bin/claude", tmuxPath: "/opt/homebrew/bin/tmux", codexPath: "/opt/codex/bin/codex",
            explicitProjects: true
        ).addingProjects([demo.path])
    }

    /// The agent `DurableRig.agent` names runs until it is killed (unless `survivesKill`);
    /// every other process is gone.
    var probe: OrphanReaper.Probe {
        let (killed, survives) = (killed, survivesKill)
        return OrphanReaper.Probe(
            startTime: { pid in
                guard pid == DurableRig.agent.pid, survives.value || killed.all.isEmpty else { return nil }
                return DurableRig.agent.startedAt
            },
            executable: { _ in "/usr/bin/node" }, pgid: { $0 }, killGroup: { group, signal in killed.add(group, signal) })
    }
    /// The agent outlives its kill.
    let survivesKill = RigFlag()

    /// The collection limit a host given `collectWait` uses.
    static let collectLimit: Duration = .seconds(60)

    /// A host on the shared store, started after `cause` (a crash unless said otherwise).
    /// With `runtime`, that one instead of the rig's stubs and fake brokers.
    func host(
        after cause: RestartCause = .hostCrash, brokered: Bool = true, settleLimit: Duration? = nil, runtime given: AgentRuntime? = nil,
        collectWait: (@Sendable (Duration) async -> Void)? = nil
    ) async throws -> Host {
        let timeline = DriveScripts.timeline()
        var runtime = AgentRuntime(
            makeTransport: { _ in NoTransport() }, makeSession: { [agents] spec, make in agents.driver(spec, make) },
            clock: { Date() })
        if brokered { runtime.broker = brokers.runtime }
        if let given { runtime = given }
        let (clock, ids, home) = (clock, ids, base.appendingPathComponent("home").path)
        let engine = HostEngine(
            store: store, rules: RuleEngine(home: HostEngine.noHome),
            tmux: TmuxController(runner: ScriptedRunner(), tmux: URL(fileURLWithPath: config.tmuxPath), server: "mc-fake", sleep: { _ in }),
            notifier: NtfyNotifier(config: config.ntfy, http: poster, log: { _ in }), paths: paths, config: config,
            hookBinary: URL(fileURLWithPath: "/opt/mc/bin/mc-hook"), clock: { clock.now }, log: lines.sink, timeline: timeline,
            gitTools: .none, hookProcesses: FakeHookProcesses(), git: .none(hostRoot: paths.root), runtime: runtime, agentEnvironment: { ["HOME": home, "PATH": "/usr/bin:/bin"] }, orphanProbe: probe,
            newSessionId: { [fixedId] in fixedId ?? ids.next() })
        if let settleLimit { await engine.useSettleLimit(settleLimit) }
        if let collectWait { await engine.useCollectLimit(DurableRig.collectLimit, wait: collectWait) }
        latest.withLock { $0 = engine }
        try await engine.start(after: cause)
        return Host(engine: engine, timeline: timeline)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: base)
    }

    func status(_ id: String) -> SessionStatus? {
        (try? store.sessions())?.first { $0.id == id }?.status
    }

    func pendingDecisions() -> [DecisionRecord] {
        (try? store.pendingDecisions()) ?? []
    }

    /// Starts a session in `demo` on `host` and returns its id.
    func startSession(on host: Host) async throws -> String {
        let before = Set(((try? store.sessions()) ?? []).map(\.id))
        let reply = await host.engine.handle(.startSession(projectPath: project, prompt: nil, permissionMode: .rules, agent: .claude))
        #expect(reply == [])
        return try #require(((try? store.sessions()) ?? []).first { !before.contains($0.id) }?.id)
    }

    /// The session's conversation as a client that starts watching now is sent it.
    func timelineIds(_ id: String, on host: Host) async -> [String] {
        guard let session = ((try? store.sessions()) ?? []).first(where: { $0.id == id }) else { return [] }
        let watcher = TimelineRecorder()
        await host.timeline.watch(session, after: nil, client: watcher.client)
        await host.timeline.unwatch(sessionId: id, clientId: watcher.id)
        return watcher.messages.flatMap { message -> [String] in
            guard case .timeline(_, let items, _) = message else { return [] }
            return items.map(\.id)
        }
    }
}

/// A switch a test turns on.
final class RigFlag: Sendable {
    private let state = Mutex(false)
    var value: Bool { state.withLock { $0 } }
    func set() { state.withLock { $0 = true } }
}

/// Session ids as the harness makes them, counted across the rig's hosts.
final class IdCounter: Sendable {
    private let count = Mutex(0)

    func next() -> String {
        count.withLock { value in
            value += 1
            return DriveScripts.sessionId(value)
        }
    }
}

extension AgentEvent {
    static func row(_ n: Int) -> AgentEvent {
        .item(TimelineItem(id: "row-\(n)", at: Date(timeIntervalSince1970: Double(n)), kind: .assistantText(text: "row \(n)")))
    }
}

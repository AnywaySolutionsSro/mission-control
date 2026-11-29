import Darwin
import Foundation

/// The host that is connected to a broker, as the broker sees it.
struct BrokerPeer: Sendable {
    /// Tells one connection from the next.
    let id: UInt64
    /// The process on the other end; nil when the socket cannot say.
    let pid: Int32?
    /// Queues one message for the peer, behind those queued before it. It never waits.
    let send: @Sendable (BrokerToHost) -> Void
    /// More is queued for the peer than it takes: it reads slowly.
    let isCongested: @Sendable () -> Bool
    /// Returns once the queue is short again, or the peer is gone.
    let drained: @Sendable () async -> Void
    let close: @Sendable () -> Void
}

/// The reasons a `refused` carries. A host shows or maps them; it never parses anything else.
public enum BrokerRefusal {
    public static let diskFull = "disk full"
    public static let journalFull = "journal full"
    public static let journalUnavailable = "journal unavailable"
    public static let lineTooLarge = "line too large"
    /// The line holds a newline: it would reach the agent as two messages.
    public static let invalidLine = "invalid line"
    public static let agentExited = "agent exited"
    /// The agent's stdin is closed, by the host or by the agent.
    public static let inputClosed = "agent input closed"
    /// The write is journaled, but the agent's stdin closed before it was written.
    public static let notDelivered = "not delivered"
    /// The agent does not read its stdin, and too much is already waiting for it.
    public static let agentNotReading = "agent not reading"

    static func reason(_ failure: JournalFailure) -> String {
        switch failure {
        case .full: journalFull
        case .io(let code) where code == ENOSPC || code == EDQUOT: diskFull
        case .lineTooLarge: lineTooLarge
        case .finished: agentExited
        default: journalUnavailable
        }
    }
}

/// What `octopod-agentd` exits with.
public enum BrokerStatus {
    public static let ok: Int32 = 0
    /// The arguments were refused (`EX_USAGE`).
    public static let usage: Int32 = 64
    /// The agent could not be started. The journal holds an exit that says so.
    public static let agentFailed: Int32 = 70
    /// Launcher mode could not start the broker (`EX_OSERR`).
    public static let spawnFailed: Int32 = 71
    /// The data folder, the journal or the socket cannot be used (`EX_CANTCREAT`).
    public static let unusable: Int32 = 73
    /// Another broker has this session, or listens on its socket (`EX_TEMPFAIL`).
    public static let busy: Int32 = 75
}

/// One session's broker: it owns the agent's process and the journal, and outlives the app.
///
/// - **Journal before deliver.** A line from the agent is appended to the journal before it
///   is sent to the host, and a line from the host before it is written to the agent.
/// - **What cannot be journaled is not delivered.** When an append fails, the broker stops
///   reading the agent, reports `degraded` and tries again. The agent's pipe pushes back, so
///   nothing is lost. A write that cannot be journaled is `refused`.
/// - **One host.** A second host gets `busy` unless the first one's process is gone. With no
///   host the agent runs on and its output is journaled.
/// - **Opaque lines.** The broker never reads an agent's line beyond the journal's prefix test.
///
/// The methods a connection calls (`attach`, `handle`, `detach`) are in `AgentBroker+Host.swift`.
public actor AgentBroker {
    public struct Limits: Sendable, Equatable {
        /// How long the broker waits before it tries a failed append again.
        public var retryInterval: Duration
        /// The grace a `SIGTERM` gives the agent.
        public var terminateGrace: Duration
        /// How many writes, and how many of their bytes, may wait for an agent that does not
        /// read. Past that a write is refused before it is journaled.
        public var maxQueuedWrites: Int
        public var maxQueuedWriteBytes: Int

        public init(
            retryInterval: Duration = .seconds(1), terminateGrace: Duration = .seconds(5), maxQueuedWrites: Int = 1_024,
            maxQueuedWriteBytes: Int = 32 << 20
        ) {
            self.retryInterval = retryInterval
            self.terminateGrace = terminateGrace
            self.maxQueuedWrites = maxQueuedWrites
            self.maxQueuedWriteBytes = maxQueuedWriteBytes
        }
    }

    /// The `stderrTail` of the exit that is journaled when the agent never started.
    static let startFailure = "octopod-agentd could not start the agent"

    let arguments: BrokerArguments
    let transport: any AgentTransport
    let clock: BrokerClock
    let limits: Limits
    let build: String
    let isAlive: @Sendable (Int32) -> Bool

    var journal: Journal
    var power: BrokerPower
    /// The attached host.
    var host: BrokerPeer?
    /// The agent's process, once it has started.
    var agent: ProcessIdentity?
    /// Why the agent is not read, while the journal takes nothing.
    var degraded: BrokerDegradation?
    /// The attached host reads slower than the agent writes.
    var congested = false
    /// The shortest grace a stop was asked with.
    var stopGrace: Duration?
    /// What is on its way to the agent's stdin: see `AgentBroker+Host.swift`.
    var input = BrokerInput()
    /// When the agent last wrote, on `clock`.
    var lastOutput: Duration?
    var powerTimer: Task<Void, Never>?
    /// What `run` returned.
    var result: Int32?
    /// `run` has started the agent, or failed to.
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    /// `isAlive` says whether a process still exists: a host whose process is gone no longer
    /// holds the broker. `build` is the broker's own, for `welcome` and `meta.json`.
    public init(
        arguments: BrokerArguments, transport: any AgentTransport, journal: consuming Journal, power: any PowerAssertions,
        isAlive: @escaping @Sendable (Int32) -> Bool, clock: BrokerClock, build: String, limits: Limits = .init()
    ) {
        self.arguments = arguments
        self.transport = transport
        self.journal = journal
        self.power = BrokerPower(power)
        self.isAlive = isAlive
        self.clock = clock
        self.build = build
        self.limits = limits
    }

    /// The agent is being read: the journal takes its lines and the host keeps up.
    var isReadingAgent: Bool { degraded == nil && !congested && result == nil }

    /// Starts the agent and runs until it has exited and the journal is final. Returns the
    /// status the process exits with.
    public func run() async -> Int32 {
        let events: AsyncStream<TransportEvent>
        do {
            events = try transport.start()
        } catch {
            markStarted()
            await finish(AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: Self.startFailure))
            return conclude(BrokerStatus.agentFailed)
        }
        agent = await transport.identity()
        markStarted()
        writeMeta()
        await finish(await pump(events))
        return conclude(BrokerStatus.ok)
    }

    /// Returns once `run` has started the agent, or has failed to. A connection waits for
    /// this before it attaches, so a `welcome` never describes an agent that is still to come.
    func ready() async {
        guard !started else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    private func markStarted() {
        started = true
        let waiters = startWaiters
        startWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// `SIGTERM`: stops the agent's process group gracefully. `run` then ends as after any exit.
    public func terminate() async {
        await stop(grace: limits.terminateGrace)?.value
    }

    /// Asks the transport to stop the agent, unless a stop with the same or a shorter grace
    /// is already under way.
    func stop(grace: Duration) -> Task<Void, Never>? {
        if let stopGrace, stopGrace <= grace { return nil }
        stopGrace = grace
        return Task { [transport] in _ = await transport.stop(grace: grace) }
    }

    // MARK: - The agent's output

    /// Journals and delivers every line until the agent exits, and returns how it ended.
    private func pump(_ events: AsyncStream<TransportEvent>) async -> AgentExit {
        await waitForHost()
        for await event in events {
            switch event {
            case .line(let line): await deliver(line)
            // The transport dropped a line that is longer than any journal record.
            case .oversizedLine: break
            case .exited(let exit): return exit
            }
            await waitForHost()
        }
        // The stream ended without an exit: the transport lost the process.
        return AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: "")
    }

    /// While the attached host has more queued than it takes, the agent is not read: the
    /// queue stays bounded. A host that is gone or detached holds nothing back.
    private func waitForHost() async {
        while let host, host.isCongested() {
            congested = true
            await host.drained()
        }
        congested = false
    }

    private func deliver(_ line: Data) async {
        let record = await journaling { journal throws(JournalFailure) in try journal.append(.agentToHost, line: line, id: nil) }
        guard let record else { return }
        noteOutput()
        host?.send(.record(record))
    }

    /// Runs `write` until the journal takes it, and returns its result. While it fails, the
    /// agent is not read and the host is told why. Nil when the line can never be journaled
    /// (it is longer than a record may be), or when the broker's task was cancelled.
    private func journaling<T>(_ write: (inout Journal) throws(JournalFailure) -> T) async -> T? {
        repeat {
            do {
                let value = try write(&journal)
                recover()
                return value
            } catch {
                if case .lineTooLarge = error { return nil }
                degrade(Self.degradation(error))
            }
        } while (try? await clock.sleep(limits.retryInterval)) != nil
        return nil
    }

    static func degradation(_ failure: JournalFailure) -> BrokerDegradation {
        switch failure {
        case .full: .journalFull
        case .io(let code) where code == ENOSPC || code == EDQUOT: .diskFull
        default: .unknown
        }
    }

    private func degrade(_ reason: BrokerDegradation) {
        guard degraded != reason else { return }
        degraded = reason
        host?.send(.degraded(reason: reason))
    }

    private func recover() {
        guard degraded != nil else { return }
        degraded = nil
        host?.send(.recovered)
    }

    // MARK: - The end

    /// Journals the exit, marks `meta.json` final and tells the attached host.
    private func finish(_ exit: AgentExit) async {
        _ = await journaling { journal throws(JournalFailure) in try journal.finish(exit) }
        guard let kept = journal.exit else { return }
        writeMeta()
        host?.send(.exited(kept, seq: journal.lastSeq))
    }

    private func conclude(_ status: Int32) -> Int32 {
        result = status
        powerTimer?.cancel()
        refreshPower()
        return status
    }

    /// Writes `meta.json`: who the broker and its agent are, and whether the journal is final.
    /// A failure is not fatal: a host that finds no usable file reads the journal instead.
    private func writeMeta() {
        guard let url = try? BrokerPaths(dataRoot: arguments.dataRoot).meta(arguments.sessionId) else { return }
        let meta = BrokerMeta(
            sessionId: arguments.sessionId, build: build, protocol: BrokerProtocol.supported.upperBound,
            broker: Self.identity(of: getpid()), agent: agent, agentExecutable: arguments.agent.executable.path,
            journalVersion: Journal.formatVersion, final: journal.exit != nil)
        try? meta.write(to: url)
    }

    /// Which process `pid` is: its group and when the kernel started it.
    static func identity(of pid: Int32, startTime: (Int32) -> Date? = Spawn.startTime(of:)) -> ProcessIdentity {
        ProcessIdentity(pid: pid, pgid: getpgid(pid), startedAt: startTime(pid) ?? Date(timeIntervalSince1970: 0))
    }
}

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
    /// Launcher mode started a broker that did not say within the time that it is ready
    /// (`EX_UNAVAILABLE`). It may still come up.
    public static let notReady: Int32 = 69
    /// Launcher mode could not start the broker, or the broker ended without a word (`EX_OSERR`).
    public static let spawnFailed: Int32 = 71
    /// The data folder, the journal or the socket cannot be used (`EX_CANTCREAT`).
    public static let unusable: Int32 = 73
    /// The agent has ended, but the journal did not take all of it: some of its last lines
    /// were given up (the exit's `lost` says how many), or the exit itself is not journaled
    /// and the journal on disk is not final (`EX_IOERR`).
    public static let journalFailed: Int32 = 74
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
/// - **It always ends.** Once the agent has exited or a stop was asked for, the journal gets
///   a bounded number of tries. Then the broker tells the host, and leaves with
///   `BrokerStatus.journalFailed`.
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
        /// How often a refused journal or `meta.json` write is tried once the agent has
        /// exited or a stop was asked for.
        public var endingTries: Int
        /// How many messages may wait for a host whose replay is still being sent. Past
        /// that the host's connection is closed: it attaches again and replays.
        public var maxHeldMessages: Int

        public init(
            retryInterval: Duration = .seconds(1), terminateGrace: Duration = .seconds(5), maxQueuedWrites: Int = 1_024,
            maxQueuedWriteBytes: Int = 32 << 20, endingTries: Int = 10, maxHeldMessages: Int = 1_024
        ) {
            self.maxHeldMessages = maxHeldMessages
            self.retryInterval = retryInterval
            self.terminateGrace = terminateGrace
            self.maxQueuedWrites = maxQueuedWrites
            self.maxQueuedWriteBytes = maxQueuedWriteBytes
            self.endingTries = endingTries
        }
    }

    /// How a journal write ended.
    private enum Journaled<T> {
        case done(T)
        /// The line is longer than a record may be.
        case tooLarge(bytes: Int)
        /// The journal refused until the broker stopped trying.
        case gaveUp
    }

    /// The `stderrTail` of the exit that is journaled when the agent never started.
    static let startFailure = "octopod-agentd could not start the agent"

    let arguments: BrokerArguments
    let transport: any AgentTransport
    let clock: BrokerClock
    let limits: Limits
    let build: String
    let isAlive: @Sendable (Int32) -> Bool
    let log: BrokerLog

    var journal: Journal
    var power: BrokerPower
    /// The attached host.
    var host: BrokerPeer?
    /// The host that is still being sent its replay, and what waits for it until then.
    var replayPeer: UInt64?
    var replayTask: Task<Void, Never>?
    var held: [BrokerToHost] = []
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
    /// Where `run` stands once the agent has started or will not: nil until then.
    private var startStatus: Int32?
    private var startWaiters: [CheckedContinuation<Int32, Never>] = []
    /// The transport has reported the agent's exit.
    private var exitSeen = false
    /// Journal writes that failed since the broker began to end.
    private var endingFailures = 0
    /// The journal refused for too long while the broker was ending: nothing is retried any more.
    private var abandoned = false
    /// The agent's lines that were given up: neither journaled nor delivered.
    private var lostLines = 0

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
        log = BrokerLog(sessionId: arguments.sessionId)
    }

    /// The agent is being read: the journal takes its lines and the host keeps up.
    var isReadingAgent: Bool { degraded == nil && !congested && result == nil }

    /// The agent has exited, or was asked to: from here on the journal is not waited for without end.
    private var isEnding: Bool { exitSeen || stopGrace != nil }

    /// Starts the agent and runs until it has exited and the journal is final, or cannot be
    /// made final. Returns the status the process exits with.
    ///
    /// `meta.json` is written first, without an agent. A broker that cannot write it does
    /// not start an agent that no host could find again. Once the agent runs, `meta.json`
    /// names it before any host may attach (`ready`): until then the agent has been given
    /// nothing, so a broker killed in between leaves an agent with no input, whose input
    /// closes with the broker. An agent that cannot be named (`nameAgent`) is stopped and
    /// never given to a host.
    public func run() async -> Int32 {
        log.note(.started)
        guard writeMeta() else {
            markStarted(BrokerStatus.unusable)
            return conclude(BrokerStatus.unusable)
        }
        // Asked to end before the agent started: it never starts.
        if stopGrace != nil {
            markStarted(BrokerStatus.ok)
            return conclude(await finish(AgentExit(status: nil, signal: nil, reason: .requested, stderrTail: ""), status: BrokerStatus.ok))
        }
        let events: AsyncStream<TransportEvent>
        do {
            events = try transport.start()
        } catch {
            log.note(.agentNotStarted)
            markStarted(BrokerStatus.agentFailed)
            let exit = AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: Self.startFailure)
            return conclude(await finish(exit, status: BrokerStatus.agentFailed))
        }
        agent = await transport.identity()
        if let agent { log.note(.agentStarted, agent.pid) }
        guard await nameAgent() else {
            // Stopped first: whoever waits for `ready` hears `unusable` only once it was asked to end.
            await stop(grace: .zero)?.value
            markStarted(BrokerStatus.unusable)
            return conclude(await finish(await pump(events), status: BrokerStatus.unusable))
        }
        markStarted(BrokerStatus.ok)
        return conclude(await finish(await pump(events), status: BrokerStatus.ok))
    }

    /// Returns once `run` has started the agent or will not, with the status so far: `ok`
    /// when the agent runs. A connection waits for this before it attaches, so a `welcome`
    /// never describes an agent that is still to come.
    func ready() async -> Int32 {
        if let startStatus { return startStatus }
        return await withCheckedContinuation { startWaiters.append($0) }
    }

    private func markStarted(_ status: Int32) {
        startStatus = status
        let waiters = startWaiters
        startWaiters = []
        waiters.forEach { $0.resume(returning: status) }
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
        log.note(.stopRequested)
        return Task { [transport] in _ = await transport.stop(grace: grace) }
    }

    // MARK: - The agent's output

    /// Journals and delivers every line until the agent exits, and returns how it ended.
    private func pump(_ events: AsyncStream<TransportEvent>) async -> AgentExit {
        await waitForHost()
        for await event in events {
            switch event {
            case .line(let line): await deliver(line)
            // The transport already dropped the line: the journal notes that it was there.
            case .oversizedLine(let bytes): await drop(bytes: bytes)
            case .exited(let exit): return exit
            }
            await waitForHost()
        }
        // The stream ended without an exit: the transport lost the process.
        return AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: "")
    }

    /// While the attached host is being sent its replay, or has more queued than it takes,
    /// the agent is not read: the queue stays bounded. A host that is gone or detached
    /// holds nothing back.
    private func waitForHost() async {
        while let host, replayPeer != nil || host.isCongested() {
            congested = true
            if let replayTask, replayPeer != nil {
                await replayTask.value
            } else {
                await host.drained()
            }
        }
        congested = false
    }

    private func deliver(_ line: Data) async {
        switch await journaling({ journal throws(JournalFailure) in try journal.append(.agentToHost, line: line, id: nil) }) {
        case .done(let record):
            noteOutput()
            tell(.record(record))
        case .tooLarge(let bytes):
            await drop(bytes: bytes)
        case .gaveUp:
            lostLines += 1
        }
    }

    /// A line that no record can hold still gets a number: the host is told that a line of
    /// that length was there and is gone, so a driver that waits for it can stop waiting.
    private func drop(bytes: Int) async {
        guard case .done(let drop) = await journaling({ journal throws(JournalFailure) in try journal.appendDrop(bytes: bytes) }) else {
            lostLines += 1
            return
        }
        noteOutput()
        tell(.dropped(drop))
    }

    /// Runs `write` until the journal takes it. While it fails, the agent is not read and
    /// the host is told why. It stops trying when the broker's task is cancelled, and, once
    /// the broker is ending, after `Limits.endingTries` failures or one that will not go away.
    private func journaling<T>(_ write: (inout Journal) throws(JournalFailure) -> T) async -> Journaled<T> {
        repeat {
            do {
                let value = try write(&journal)
                recover()
                return .done(value)
            } catch {
                if case .lineTooLarge(let bytes) = error { return .tooLarge(bytes: bytes) }
                degrade(Self.degradation(error), errno: BrokerLog.errno(error))
                noteFailure(error)
            }
        } while await pauseBeforeRetry()
        return .gaveUp
    }

    /// Counts a failure against the bound, once the broker is ending.
    private func noteFailure(_ failure: JournalFailure) {
        guard isEnding, !abandoned else { return }
        endingFailures += 1
        guard Self.isPermanent(failure) || endingFailures >= limits.endingTries else { return }
        abandoned = true
        log.note(.journalGivenUp, BrokerLog.errno(failure))
    }

    /// False when there is no next try.
    private func pauseBeforeRetry() async -> Bool {
        guard !abandoned else { return false }
        return (try? await clock.sleep(limits.retryInterval)) != nil
    }

    /// A full disk, a quota and a full journal can pass: the user frees space, the host
    /// checkpoints. Any other failure (`EIO`, `EACCES`, `ENOENT`, a damaged journal) is not
    /// expected to.
    static func isPermanent(_ failure: JournalFailure) -> Bool {
        switch failure {
        case .full: false
        case .io(let code): code != ENOSPC && code != EDQUOT
        default: true
        }
    }

    static func degradation(_ failure: JournalFailure) -> BrokerDegradation {
        switch failure {
        case .full: .journalFull
        case .io(let code) where code == ENOSPC || code == EDQUOT: .diskFull
        default: .unknown
        }
    }

    private func degrade(_ reason: BrokerDegradation, errno: Int32) {
        guard degraded != reason else { return }
        degraded = reason
        log.note(.journalRefused, errno)
        tell(.degraded(reason: reason))
    }

    private func recover() {
        guard degraded != nil else { return }
        degraded = nil
        tell(.recovered)
    }

    // MARK: - The end

    /// Journals the exit, marks `meta.json` final and tells the attached host, and waits
    /// until a replay that is still being sent is through. Returns `status`, or
    /// `journalFailed` when lines were given up or the journal never took the exit.
    ///
    /// The exit carries the number of lines that were given up (`AgentExit.lost`), so a
    /// final journal that misses the agent's last lines says so. When the exit itself is
    /// not journaled, the host is told it with the number it would have had, and finds a
    /// journal that is not final.
    private func finish(_ agentExit: AgentExit, status: Int32) async -> Int32 {
        exitSeen = true
        let exit = AgentExit(
            status: agentExit.status, signal: agentExit.signal, reason: agentExit.reason, stderrTail: agentExit.stderrTail, lost: lostLines)
        _ = await journaling { journal throws(JournalFailure) in try journal.finish(exit) }
        if let kept = journal.exit {
            await saveFinalMeta()
            tell(.exited(kept, seq: journal.lastSeq))
        } else {
            log.note(.exitNotJournaled)
            tell(.exited(exit, seq: journal.lastSeq + 1))
        }
        await replayTask?.value
        guard journal.exit != nil, lostLines == 0 else {
            log.note(.linesLost, Int32(clamping: lostLines))
            return BrokerStatus.journalFailed
        }
        return status
    }

    private func conclude(_ status: Int32) -> Int32 {
        result = status
        log.note(.ended, status)
        powerTimer?.cancel()
        refreshPower()
        return status
    }

    // MARK: - meta.json

    /// Writes `meta.json`: who the broker and its agent are, and whether the journal is
    /// final. False when it could not be written.
    private func writeMeta() -> Bool {
        guard let url = try? BrokerPaths(dataRoot: arguments.dataRoot).meta(arguments.sessionId) else { return false }
        let meta = BrokerMeta(
            sessionId: arguments.sessionId, build: build, protocol: BrokerProtocol.supported.upperBound,
            broker: Self.identity(of: getpid()), agent: agent, agentExecutable: arguments.agent.executable.path,
            journalVersion: Journal.formatVersion, final: journal.exit != nil)
        guard (try? meta.write(to: url)) != nil else {
            log.note(.metaNotWritten)
            return false
        }
        return true
    }

    /// Writes `meta.json` naming the started agent. A write that fails is tried again on the
    /// retry tick, `Limits.endingTries` more times at most, and not once the agent is being
    /// stopped. False when it was never written.
    private func nameAgent() async -> Bool {
        var tries = 0
        while !writeMeta() {
            guard tries < limits.endingTries, stopGrace == nil, (try? await clock.sleep(limits.retryInterval)) != nil else {
                return false
            }
            tries += 1
        }
        return true
    }

    /// The last write, with the journal final: tried `Limits.endingTries` more times, then
    /// left. A host that finds an older file reads the journal, which is the truth.
    private func saveFinalMeta() async {
        var tries = 0
        while !writeMeta(), tries < limits.endingTries, (try? await clock.sleep(limits.retryInterval)) != nil {
            tries += 1
        }
    }

    /// Which process `pid` is: its group and when the kernel started it.
    static func identity(of pid: Int32, startTime: (Int32) -> Date? = Spawn.startTime(of:)) -> ProcessIdentity {
        ProcessIdentity(pid: pid, pgid: getpgid(pid), startedAt: startTime(pid) ?? Date(timeIntervalSince1970: 0))
    }
}

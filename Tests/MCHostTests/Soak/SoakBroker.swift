import Foundation
import MCProtocol
import Synchronization
@testable import MCHost

/// The soak's broker: the real `Journal` (on `MemoryJournalFiles`, with the real limits and
/// Claude's ephemeral prefixes) and a `LoadAgent`, kept apart from the hosts that attach to
/// it, as `octopod-agentd` is. It does what spec §6a asks of a broker and no more:
/// - **journal before deliver:** an agent line is appended, then handed to the attached
///   host; a host's write is appended under its id, then given to the agent;
/// - **exactly once:** a write whose id is journaled already is taken without effect;
/// - **re-attach:** a host that attaches gets every kept record as its replay, then the
///   live stream;
/// - **compaction:** the host's `pin` and `checkpoint` go to the journal as they are.
///
/// Everything runs on the soak's virtual clock. A journal that refuses an append (full, or
/// any other failure) is a finding: it is counted, never hidden.
final class SoakBroker: Sendable {
    struct Counts: Sendable, Equatable {
        /// Writes of the host that the journal already had under their id.
        var repeatedWrites = 0
        /// Appends the journal refused, by reason.
        var refusals: [String] = []
        /// The most the journal's files held at once.
        var maxBytes = 0
    }

    let files = MemoryJournalFiles()
    let agent = LoadAgent()
    private let journal: Mutex<Journal>
    private let attached = Mutex<SoakTransport?>(nil)
    private let counts = Mutex(Counts())

    init(clock: VirtualClock, limits: JournalLimits = JournalLimits()) throws {
        let folder = URL(fileURLWithPath: "/soak/agents/\(LoadLines.session)", isDirectory: true)
        journal = Mutex(try Journal(
            directory: folder, limits: limits, ephemeralPrefixes: ClaudeLaunch.ephemeralPrefixes, files: files,
            clock: { clock.date }))
    }

    var tally: Counts { counts.withLock { $0 } }

    /// The bytes the journal counts as essential and as ephemeral (`Journal`'s own view).
    var journalBytes: (essential: Int, ephemeral: Int) {
        journal.withLock { ($0.essentialBytes, $0.ephemeralBytes) }
    }

    /// The number of the journal's last record.
    var lastSeq: Int64 { journal.withLock { $0.lastSeq } }

    /// Every record the journal holds now, as an attaching host gets them.
    func replay() -> TransportReplay? {
        journal.withLock { journal in
            guard let kept = try? journal.records(after: nil) else { return nil }
            return TransportReplay(records: kept.records, gaps: kept.gaps, drops: kept.drops, exit: journal.exit)
        }
    }

    /// A host connects: a launch (no replay) or an attach (everything kept is replayed).
    func connect(replaying: Bool) -> SoakTransport {
        let past = replaying ? replay() : nil
        let transport = SoakTransport(broker: self, replay: past)
        attached.withLock { $0 = transport }
        return transport
    }

    func disconnect(_ transport: SoakTransport) {
        attached.withLock { if $0 === transport { $0 = nil } }
    }

    /// The agent writes one line: journaled, then delivered to the host that is attached.
    func agentWrites(_ line: String) {
        let data = Data(line.utf8)
        guard let record = append(.agentToHost, data, id: nil) else { return }
        attached.withLock { $0 }?.deliver(record)
    }

    /// The host writes one line under `id`: journaled, then read by the agent, whose answer
    /// is journaled and delivered in turn. A repeated id changes nothing.
    func hostWrites(_ line: Data, id: UUID) -> Bool {
        let outcome = journal.withLock { journal -> Result<JournalRecord, JournalFailure> in
            do throws(JournalFailure) {
                return .success(try journal.append(.hostToAgent, line: line, id: id))
            } catch {
                return .failure(error)
            }
        }
        switch outcome {
        case .success:
            noteSize()
            agent.read(line).forEach(agentWrites)
            return true
        case .failure(.duplicateWrite):
            counts.withLock { $0.repeatedWrites += 1 }
            return true
        case .failure(let failure):
            counts.withLock { $0.refusals.append("\(failure)") }
            return false
        }
    }

    func pin(through seq: Int64) {
        journal.withLock { $0.pin(through: seq) }
    }

    func checkpoint(through seq: Int64) {
        journal.withLock { _ = $0.checkpoint(through: seq) }
        noteSize()
    }

    private func append(_ direction: JournalRecord.Direction, _ line: Data, id: UUID?) -> JournalRecord? {
        let outcome = journal.withLock { journal -> Result<JournalRecord, JournalFailure> in
            do throws(JournalFailure) {
                return .success(try journal.append(direction, line: line, id: id))
            } catch {
                return .failure(error)
            }
        }
        guard case .success(let record) = outcome else {
            if case .failure(let failure) = outcome { counts.withLock { $0.refusals.append("\(failure)") } }
            return nil
        }
        noteSize()
        return record
    }

    /// Notes the journal's size as it counts it: essential (the pinned copy in it) plus
    /// the ephemeral ring.
    private func noteSize() {
        let size = journal.withLock { $0.essentialBytes + $0.ephemeralBytes }
        counts.withLock { $0.maxBytes = max($0.maxBytes, size) }
    }
}

/// One host's link to the `SoakBroker`: a `DurableTransport` whose stream hands out the
/// journaled lines in order and whose `position()` is the number of the last one the reader
/// took, as `BrokerTransport`'s is.
final class SoakTransport: DurableTransport, Sendable {
    private struct Queue {
        var items: [(seq: Int64, event: TransportEvent)] = []
        var head = 0
        var waiter: CheckedContinuation<TransportEvent?, Never>?
        var finished = false
        var taken: Int64 = 0
    }

    private let broker: SoakBroker
    private let past: TransportReplay?
    private let queue: Mutex<Queue>
    let gaps: AsyncStream<ClosedRange<Int64>> = AsyncStream { $0.finish() }
    let degradation: AsyncStream<BrokerDegradation?> = AsyncStream { $0.finish() }

    init(broker: SoakBroker, replay: TransportReplay?) {
        self.broker = broker
        past = replay
        queue = Mutex(Queue(taken: replay?.records.last?.seq ?? 0))
    }

    /// A journaled line of the agent, for the reader.
    func deliver(_ record: JournalRecord) {
        let waiter = queue.withLock { queue -> CheckedContinuation<TransportEvent?, Never>? in
            guard !queue.finished else { return nil }
            guard let waiter = queue.waiter else {
                queue.items.append((record.seq, .line(record.line)))
                return nil
            }
            queue.waiter = nil
            queue.taken = record.seq
            return waiter
        }
        waiter?.resume(returning: .line(record.line))
    }

    private func next() async -> TransportEvent? {
        await withCheckedContinuation { (waiter: CheckedContinuation<TransportEvent?, Never>) in
            let ready = queue.withLock { queue -> TransportEvent?? in
                if queue.head < queue.items.count {
                    let item = queue.items[queue.head]
                    queue.head += 1
                    if queue.head == queue.items.count {
                        queue.items = []
                        queue.head = 0
                    }
                    if case .line = item.event { queue.taken = item.seq }
                    return .some(item.event)
                }
                if queue.finished { return .some(nil) }
                queue.waiter = waiter
                return nil
            }
            if let ready { waiter.resume(returning: ready) }
        }
    }

    private func finish(with last: TransportEvent?) {
        let waiter = queue.withLock { queue -> CheckedContinuation<TransportEvent?, Never>? in
            guard !queue.finished else { return nil }
            queue.finished = true
            // Lines the reader did not take stay in the journal, for the next replay.
            queue.items = []
            queue.head = 0
            guard let waiter = queue.waiter else {
                if let last { queue.items.append((0, last)) }
                return nil
            }
            queue.waiter = nil
            return waiter
        }
        waiter?.resume(returning: last)
        broker.disconnect(self)
    }

    // MARK: DurableTransport

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> {
        AsyncStream(unfolding: { [self] in await next() })
    }

    func replay() async -> TransportReplay? { past }

    func write(_ line: Data) async throws(TransportFailure) {
        try await write(line, id: UUID())
    }

    func write(_ line: Data, id: UUID) async throws(TransportFailure) {
        guard !queue.withLock({ $0.finished }) else { throw .notRunning }
        guard broker.hostWrites(line, id: id) else { throw .writeFailed(errno: EDQUOT) }
    }

    func closeInput() async {}
    func identity() async -> ProcessIdentity? { nil }
    func position() async -> Int64 { queue.withLock { $0.taken } }
    func failure() async -> BrokerFailure? { nil }
    func pin(through seq: Int64) async { broker.pin(through: min(seq, await position())) }
    func checkpoint(through seq: Int64) async { broker.checkpoint(through: min(seq, await position())) }

    func stop(grace: Duration) async -> AgentExit {
        let exit = AgentExit(status: 0, signal: nil, reason: .requested, stderrTail: "")
        finish(with: .exited(exit))
        return exit
    }

    /// The host lets go: the stream ends without `exited`; the broker and agent run on.
    func detach() async {
        finish(with: nil)
    }
}

/// The soak's clock: virtual, moved by the soak only. Read as a `Date` by the journal, the
/// driver and the timeline, and as a `ContinuousClock.Instant` by the timeline service.
final class VirtualClock: Sendable {
    private let elapsed = Mutex<Duration>(.zero)
    private let start = Date(timeIntervalSince1970: 1_900_000_000)
    private let origin = ContinuousClock.now

    var now: Duration { elapsed.withLock { $0 } }
    var date: Date { start.addingTimeInterval(Self.seconds(now)) }
    var instant: ContinuousClock.Instant { origin.advanced(by: now) }

    func advance(_ step: Duration) {
        elapsed.withLock { $0 += step }
    }

    static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}

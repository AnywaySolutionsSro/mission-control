import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A broker's transport as a session sees it: a replay (or none, for a launch), a live side
/// the test writes by hand, and everything a `DurableTransport` is asked, recorded.
final class DurableDouble: DurableTransport, @unchecked Sendable {
    struct Write: Equatable {
        let id: UUID
        let line: JSONValue
    }

    let inner: ReplayedTransport
    let gaps: AsyncStream<ClosedRange<Int64>>
    let degradation: AsyncStream<BrokerDegradation?>
    /// What the test says the broker reports, and the ranges it says are missing.
    let degrade: AsyncStream<BrokerDegradation?>.Continuation
    let missing: AsyncStream<ClosedRange<Int64>>.Continuation
    private let lock = NSLock()
    private var tried: [Write] = []
    private var plain = 0
    private var pinned: [Int64] = []
    private var cut: [Int64] = []
    private var detaches = 0
    private var stops = 0
    private var place: Int64 = 0
    private var broken: BrokerFailure?
    private var failures: [TransportFailure] = []
    private var holdsWrites = false
    private var heldWrites: [CheckedContinuation<Void, Never>] = []
    private var answersStop = true
    private var holdsPosition = false
    private var heldPositions: [CheckedContinuation<Void, Never>] = []

    init(_ past: TransportReplay?, held: Bool = false) {
        inner = ReplayedTransport(past, held: held)
        (gaps, missing) = AsyncStream<ClosedRange<Int64>>.makeStream()
        (degradation, degrade) = AsyncStream<BrokerDegradation?>.makeStream()
        place = past?.records.last?.seq ?? 0
    }

    /// Every `write(_:id:)`, the failed ones too.
    var writes: [Write] { lock.withLock { tried } }
    /// The lines that reached the process.
    var written: [JSONValue] { inner.written }
    /// Calls of `write(_:)`, which gives the session no id to repeat.
    var plainWrites: Int { lock.withLock { plain } }
    var pins: [Int64] { lock.withLock { pinned } }
    var checkpoints: [Int64] { lock.withLock { cut } }
    var detachCalls: Int { lock.withLock { detaches } }
    var stopCalls: Int { lock.withLock { stops } }
    var heldWriteCount: Int { lock.withLock { heldWrites.count } }

    func send(_ json: String) { inner.send(json) }
    func move(to seq: Int64) { lock.withLock { place = seq } }
    func fail(with failure: BrokerFailure?) { lock.withLock { broken = failure } }
    /// The next writes fail with these, in order.
    func failWrites(_ next: [TransportFailure]) { lock.withLock { failures = next } }
    /// A stop that gets no exit: the stream just ends.
    func ignoreStops() { lock.withLock { answersStop = false } }
    func holdWrites() { lock.withLock { holdsWrites = true } }
    /// `position()` does not answer until `releasePositions()`.
    func holdPositions() { lock.withLock { holdsPosition = true } }
    var heldPositionCount: Int { lock.withLock { heldPositions.count } }

    /// Answers the calls that wait, the one that came last first.
    func releasePositions() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holdsPosition = false
            defer { heldPositions = [] }
            return heldPositions
        }
        for waiter in waiting.reversed() { waiter.resume() }
    }

    func releaseWrites() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holdsWrites = false
            defer { heldWrites = [] }
            return heldWrites
        }
        for waiter in waiting { waiter.resume() }
    }

    /// The stream ends without `exited`, as when the link to the broker is lost.
    func dropLink(_ failure: BrokerFailure?) {
        fail(with: failure)
        inner.live.output.finish()
    }

    // MARK: DurableTransport

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> { try inner.start() }
    func replay() async -> TransportReplay? { await inner.replay() }
    func closeInput() async {}
    func identity() async -> ProcessIdentity? { nil }
    func position() async -> Int64 {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let waits = lock.withLock { () -> Bool in
                if holdsPosition { heldPositions.append(waiter) }
                return holdsPosition
            }
            if !waits { waiter.resume() }
        }
        return lock.withLock { place }
    }
    func failure() async -> BrokerFailure? { lock.withLock { broken } }
    func pin(through seq: Int64) async { lock.withLock { pinned.append(seq) } }
    func checkpoint(through seq: Int64) async { lock.withLock { cut.append(seq) } }

    func write(_ line: Data) async throws(TransportFailure) {
        lock.withLock { plain += 1 }
        try await inner.write(line)
    }

    func write(_ line: Data, id: UUID) async throws(TransportFailure) {
        let value = (try? JSONDecoder().decode(JSONValue.self, from: line)) ?? .null
        let failure = lock.withLock { () -> TransportFailure? in
            tried.append(Write(id: id, line: value))
            return failures.isEmpty ? nil : failures.removeFirst()
        }
        if let failure { throw failure }
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let waits = lock.withLock { () -> Bool in
                if holdsWrites { heldWrites.append(waiter) }
                return holdsWrites
            }
            if !waits { waiter.resume() }
        }
        try await inner.write(line)
    }

    func stop(grace: Duration) async -> AgentExit {
        let answers = lock.withLock { () -> Bool in
            stops += 1
            return answersStop
        }
        releaseWrites()
        inner.release()
        guard answers else {
            dropLink(.stopTimedOut)
            return AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: "")
        }
        return await inner.live.stop(grace: grace)
    }

    func detach() async {
        lock.withLock { detaches += 1 }
        releaseWrites()
        inner.release()
        inner.live.output.finish()
    }
}

/// What the durable-session tests share.
enum DurableHarness {
    typealias H = SessionHarness
    typealias R = RestoreHarness

    static func make(
        replay: TransportReplay?, held: Bool = false, spec: AgentLaunchSpec = H.spec(), timeout: Duration = .seconds(30),
        writeTimeout: Duration = .milliseconds(200), clock: SetClock = SetClock(R.hostTime), log: SessionLog = SessionLog()
    ) -> (ClaudeSession, DurableDouble) {
        let transport = DurableDouble(replay, held: held)
        let session = ClaudeSession(
            spec: spec, transport: transport, clock: { clock.read() }, requestTimeout: timeout, writeTimeout: writeTimeout,
            stopWait: .milliseconds(20), log: { log.add($0) })
        return (session, transport)
    }

    static func make(replay fixture: String) -> (ClaudeSession, DurableDouble) {
        make(replay: R.replay(fixture))
    }

    /// A session over a broker that just launched the process, with the handshake done.
    static func launched(
        spec: AgentLaunchSpec = H.spec(), at position: Int64 = 2, writeTimeout: Duration = .milliseconds(200),
        clock: SetClock = SetClock(R.hostTime), log: SessionLog = SessionLog()
    ) async throws -> (ClaudeSession, DurableDouble) {
        let (session, transport) = make(replay: nil, spec: spec, writeTimeout: writeTimeout, clock: clock, log: log)
        let starting = Task { try await session.start() }
        await H.eventually("initialize") { transport.writes.count == 1 }
        transport.move(to: position)
        transport.send(R.initialized)
        try await starting.value
        return (session, transport)
    }

    /// The write id of the answer to the request whose line is `line`.
    static func answerId(_ request: String, line: String) -> UUID {
        ClaudeSession.derivedId("answer", request, ClaudeSession.digest(of: Data(line.utf8)))
    }

    /// One line the process writes that changes nothing, and the event that says it was read.
    static let mark = #"{"type":"auth_status","isAuthenticating":true}"#
    static let marked = AgentEvent.notice(.authRequired)

    /// Moves the reader to `seq` with a line of no consequence, and waits until it was
    /// handled. Returns the events that were taken while waiting, without the mark's own.
    @discardableResult
    static func step(_ session: ClaudeSession, _ transport: DurableDouble, to seq: Int64) async -> [AgentEvent] {
        transport.move(to: seq)
        transport.send(mark)
        return await H.events(session) { $0 == marked }.filter { $0 != marked }
    }

    static func isExit(_ event: AgentEvent) -> Bool {
        if case .exited = event { true } else { false }
    }
}

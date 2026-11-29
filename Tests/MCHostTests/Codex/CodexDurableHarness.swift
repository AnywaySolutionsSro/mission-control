import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A broker's transport as a session sees it: a replay (or none, for a launch), a live side
/// the test writes by hand, and everything a `DurableTransport` is asked, recorded.
final class CodexDurableDouble: DurableTransport, @unchecked Sendable {
    struct Write: Equatable {
        let id: UUID
        let line: JSONValue
    }

    let inner: CodexReplayedTransport
    let gaps: AsyncStream<ClosedRange<Int64>>
    let degradation: AsyncStream<BrokerDegradation?>
    /// What the test says the broker reports.
    let degrade: AsyncStream<BrokerDegradation?>.Continuation
    let skip: AsyncStream<ClosedRange<Int64>>.Continuation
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

    init(_ past: TransportReplay?, held: Bool = false) {
        inner = CodexReplayedTransport(past, held: held)
        (gaps, skip) = AsyncStream<ClosedRange<Int64>>.makeStream()
        (degradation, degrade) = AsyncStream<BrokerDegradation?>.makeStream()
        place = past?.records.last?.seq ?? 0
    }

    /// Every `write(_:id:)`, the failed ones too, without the lists a session reads again
    /// after a restore (`CodexRestore.rereads`).
    var writes: [Write] { lock.withLock { tried }.filter { !CodexRestore.isReread($0.line) } }
    /// The lines that reached the process, without those re-reads.
    var written: [JSONValue] { inner.written }
    /// Calls of `write(_:)`, which gives the session no id to repeat.
    var plainWrites: Int { lock.withLock { plain } }
    var pins: [Int64] { lock.withLock { pinned } }
    var checkpoints: [Int64] { lock.withLock { cut } }
    var detachCalls: Int { lock.withLock { detaches } }
    var stopCalls: Int { lock.withLock { stops } }
    var heldWriteCount: Int { lock.withLock { heldWrites.count } }
    var live: CodexHandTransport { inner.live }

    func move(to seq: Int64) { lock.withLock { place = seq } }
    func fail(with failure: BrokerFailure?) { lock.withLock { broken = failure } }
    /// The next writes fail with these, in order.
    func failWrites(_ next: [TransportFailure]) { lock.withLock { failures = next } }
    /// A stop that gets no exit: the stream just ends.
    func ignoreStops() { lock.withLock { answersStop = false } }
    func holdWrites() { lock.withLock { holdsWrites = true } }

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
        live.end()
    }

    // MARK: DurableTransport

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> { try inner.start() }
    func replay() async -> TransportReplay? { await inner.replay() }
    func closeInput() async {}
    func identity() async -> ProcessIdentity? { nil }
    func position() async -> Int64 { lock.withLock { place } }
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
        return await live.stop(grace: grace)
    }

    func detach() async {
        lock.withLock { detaches += 1 }
        releaseWrites()
        inner.release()
        live.end()
    }
}

/// What the durable-session tests share.
enum CodexDurable {
    typealias H = CodexHarness
    typealias R = CodexRestore

    static func make(
        replay: TransportReplay?, held: Bool = false, folderTrusted: Bool = true, mode: PermissionMode = .rules,
        conversation: AgentLaunchSpec.Conversation? = nil, lastAppliedPolicy: CodexPolicy? = nil,
        clock: CodexSetClock = CodexSetClock(CodexRestore.hostTime),
        timeout: Duration = .seconds(30), writeTimeout: Duration = .milliseconds(200), log: CodexLog = CodexLog()
    ) -> (CodexSession, CodexDurableDouble) {
        let transport = CodexDurableDouble(replay, held: held)
        let session = CodexSession(
            spec: H.spec(folderTrusted: folderTrusted, mode: mode, conversation: conversation, lastAppliedPolicy: lastAppliedPolicy),
            transport: transport,
            clock: { clock.read() }, requestTimeout: timeout, writeTimeout: writeTimeout, stopWait: .milliseconds(20),
            log: { log.add($0) })
        return (session, transport)
    }

    static func make(replay fixture: String) -> (CodexSession, CodexDurableDouble) {
        make(replay: R.replay(fixture), folderTrusted: !R.untrusted.contains(fixture))
    }

    /// A session over a broker that just launched the process, with the handshake done: the
    /// hand transport answers it. The reader is at `position` when the handshake ends.
    static func launched(
        at position: Int64 = 17, mode: PermissionMode = .rules, clock: CodexSetClock = CodexSetClock(CodexRestore.hostTime),
        writeTimeout: Duration = .milliseconds(200), log: CodexLog = CodexLog()
    ) async throws -> (CodexSession, CodexDurableDouble) {
        let (session, transport) = make(replay: nil, mode: mode, clock: clock, writeTimeout: writeTimeout, log: log)
        transport.move(to: position)
        try await session.start()
        return (session, transport)
    }

    static func isExit(_ event: AgentEvent) -> Bool {
        if case .exited = event { true } else { false }
    }

    static func isTurnEnd(_ event: AgentEvent) -> Bool {
        if case .turnEnded = event { true } else { false }
    }

    static func warnings(_ events: [AgentEvent]) -> [String] {
        events.compactMap { if case .notice(.warning(let code)) = $0 { code } else { nil } }
    }

    /// The failure `work` throws, or nil.
    static func failure(_ work: () async throws -> Void) async -> AgentFailure? {
        do {
            try await work()
            return nil
        } catch {
            return error as? AgentFailure
        }
    }
}

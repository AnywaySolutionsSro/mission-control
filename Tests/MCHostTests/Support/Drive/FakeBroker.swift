import Foundation
import Synchronization
import Testing
@testable import MCHost

/// A broker the test scripts, in memory: `connect` is what a `BrokerTransport` or a
/// `BrokerScanner` is given instead of a socket. It keeps a journal, answers `hello` with a
/// welcome and the replay, applies each write id once, and can drop, refuse, stall or vanish.
final class FakeBroker: Sendable {
    static let sessionId = "6f9619ff-8b86-d011-b42d-00c04fc964ff"
    static let build = "1.4.0-312"
    static let now = Date(timeIntervalSince1970: 1_796_000_000)
    static let agent = ProcessIdentity(pid: 4_242, pgid: 4_242, startedAt: Date(timeIntervalSince1970: 1_790_000_000))
    static let requestedExit = AgentExit(status: nil, signal: SIGTERM, reason: .requested, stderrTail: "")

    /// One connection, as the broker holds it: what waits for the host to read.
    final class Connection: Sendable {
        private struct State {
            var unread: [BrokerToHost] = []
            var waiter: CheckedContinuation<BrokerToHost?, Never>?
            var ended = false
        }

        private let state = Mutex(State())

        var isEnded: Bool { state.withLock { $0.ended } }
        var unread: Int { state.withLock { $0.unread.count } }

        func push(_ message: BrokerToHost) {
            let waiter = state.withLock { state -> CheckedContinuation<BrokerToHost?, Never>? in
                guard !state.ended else { return nil }
                guard let waiter = state.waiter else {
                    state.unread.append(message)
                    return nil
                }
                state.waiter = nil
                return waiter
            }
            waiter?.resume(returning: message)
        }

        /// Ends the connection. What was pushed before is still read.
        func end() {
            let waiter = state.withLock { state in
                state.ended = true
                defer { state.waiter = nil }
                return state.waiter
            }
            waiter?.resume(returning: nil)
        }

        func next() async -> BrokerToHost? {
            await withCheckedContinuation { continuation in
                let ready: BrokerToHost?? = state.withLock { state in
                    if !state.unread.isEmpty { return .some(state.unread.removeFirst()) }
                    if state.ended { return .some(nil) }
                    state.waiter = continuation
                    return nil
                }
                if let ready { continuation.resume(returning: ready) }
            }
        }
    }

    private struct State {
        var journal: [BrokerToHost] = []
        var lastSeq: Int64 = 0
        var exit: AgentExit?
        var current: Connection?
        var connects = 0
        var hellos: [HostToBroker] = []
        var received: [HostToBroker] = []
        var receivedWrites: [(id: UUID, line: Data)] = []
        var appliedWrites: [Data] = []
        var applied: [UUID: Int64] = [:]
        var dropAfterWrites: Int?
        var refusal: String?
        var holdsWrites = false
        var receivedStops = 0
        var ignoresStops = false
        var vanished = false
        var busyAnswers = 0
        var silentCloses = 0
        var silentHellos = 0
        var connectFailures: [BrokerConnectFailure] = []
        var firstAnswer: BrokerToHost?
        var welcome: BrokerWelcome?
        var holdsReplay = false
        var dropsAfterWelcome = false
        var holdsWelcome = false
        var heldHello: (hello: HostToBroker, afterSeq: Int64?, connection: Connection)?
    }

    private let state = Mutex(State())

    init(records: [JournalRecord] = []) {
        state.withLock { state in
            state.journal = records.map(BrokerToHost.record)
            state.lastSeq = records.last?.seq ?? 0
        }
    }

    // MARK: What the test reads

    var hellos: [HostToBroker] { state.withLock { $0.hellos } }
    var received: [HostToBroker] { state.withLock { $0.received } }
    var receivedWrites: [(id: UUID, line: Data)] { state.withLock { $0.receivedWrites } }
    var appliedWrites: [Data] { state.withLock { $0.appliedWrites } }
    var receivedStops: Int { state.withLock { $0.receivedStops } }
    var connects: Int { state.withLock { $0.connects } }
    var isRunning: Bool { state.withLock { !$0.vanished && $0.exit == nil } }
    /// The host is connected and its connection was not ended by either side.
    var hasHost: Bool { state.withLock { $0.current?.isEnded == false } }
    /// What the host has not read from its connection yet.
    var unread: Int { state.withLock { $0.current?.unread ?? 0 } }

    var welcome: BrokerWelcome {
        state.withLock { state in
            state.welcome
                ?? BrokerWelcome(
                    protocol: 1, build: Self.build, sessionId: Self.sessionId, agent: state.exit == nil ? Self.agent : nil,
                    firstSeq: 1, lastSeq: state.lastSeq, agentRunning: state.exit == nil)
        }
    }

    // MARK: What the test scripts

    func dropConnectionAfterReceiving(_ writes: Int) { state.withLock { $0.dropAfterWrites = writes } }
    func refuseWrites(_ reason: String?) { state.withLock { $0.refusal = reason } }
    /// Writes are applied and not answered: an agent that does not read.
    func holdWrites() { state.withLock { $0.holdsWrites = true } }
    func ignoreStops() { state.withLock { $0.ignoresStops = true } }
    func answerBusy(times: Int) { state.withLock { $0.busyAnswers = times } }
    /// The next connections are closed without an answer to their hello.
    func closeSilently(times: Int) { state.withLock { $0.silentCloses = times } }
    /// The next hellos get no answer at all, and the connection stays open.
    func ignoreHellos(times: Int) { state.withLock { $0.silentHellos = times } }
    func failConnects(_ failures: [BrokerConnectFailure]) { state.withLock { $0.connectFailures = failures } }
    /// Every hello gets this instead of a welcome.
    func answerFirst(_ message: BrokerToHost?) { state.withLock { $0.firstAnswer = message } }
    func setWelcome(_ welcome: BrokerWelcome?) { state.withLock { $0.welcome = welcome } }
    /// The next hello is answered only with `releaseWelcome()`.
    func holdWelcome() { state.withLock { $0.holdsWelcome = true } }

    func releaseWelcome() {
        let held = state.withLock { state in
            state.holdsWelcome = false
            defer { state.heldHello = nil }
            return state.heldHello
        }
        if let held { hello(held.hello, afterSeq: held.afterSeq, on: held.connection, records: false) }
    }

    /// Every hello gets its welcome, and then the connection ends.
    func dropAfterEveryWelcome() { state.withLock { $0.dropsAfterWelcome = true } }
    /// A hello gets its welcome, and the replay only with `releaseReplay()`.
    func holdReplay() { state.withLock { $0.holdsReplay = true } }

    func releaseReplay() {
        state.withLock { state in
            state.holdsReplay = false
            state.journal.forEach { state.current?.push($0) }
        }
    }

    /// The agent writes a line: journaled, then sent to the host that is attached.
    func emit(_ record: JournalRecord) { append(.record(record), seq: record.seq) }
    func emit(_ text: String) { emit(Self.rec(state.withLock { $0.lastSeq } + 1, .agentToHost, text)) }
    func gap(_ range: ClosedRange<Int64>) { append(.gap(from: range.lowerBound, to: range.upperBound), seq: range.upperBound) }
    func drop(_ drop: JournalDrop) { append(.dropped(drop), seq: drop.seq) }

    /// Journals and sends in one step, as a broker's actor does: nothing overtakes a replay.
    private func append(_ message: BrokerToHost, seq: Int64) {
        state.withLock { state in
            state.journal.append(message)
            state.lastSeq = max(state.lastSeq, seq)
            state.current?.push(message)
        }
    }

    /// Sends the attached host a message that is not journaled.
    func tell(_ message: BrokerToHost) { state.withLock { $0.current }?.push(message) }

    /// The agent ends: the host is told, and the connection closes.
    func exit(_ exit: AgentExit) {
        let (connection, seq) = state.withLock { state in
            state.exit = exit
            state.lastSeq += 1
            return (state.current, state.lastSeq)
        }
        connection?.push(.exited(exit, seq: seq))
        connection?.end()
    }

    /// The host's connection breaks. The broker runs on.
    func dropConnection() { state.withLock { $0.current }?.end() }

    /// The broker is gone: its connection ends and nobody listens any more.
    func vanish() {
        state.withLock { state in
            state.vanished = true
            return state.current
        }?.end()
    }

    // MARK: The host's side

    var connect: BrokerConnect {
        { [self] _ async throws(BrokerConnectFailure) in try open() }
    }

    private func open() throws(BrokerConnectFailure) -> BrokerLink {
        let connection = Connection()
        let failure = state.withLock { state -> BrokerConnectFailure? in
            state.connects += 1
            if state.vanished { return .gone }
            if !state.connectFailures.isEmpty { return state.connectFailures.removeFirst() }
            return nil
        }
        if let failure { throw failure }
        return BrokerLink(
            send: { [self] message in receive(message, on: connection) },
            next: { await connection.next() },
            close: { connection.end() })
    }

    private func receive(_ message: HostToBroker, on connection: Connection) {
        guard !connection.isEnded else { return }
        state.withLock { $0.received.append(message) }
        switch message {
        case .hello(_, _, let afterSeq): hello(message, afterSeq: afterSeq, on: connection)
        case .write(let id, let line): write(id, line, on: connection)
        case .stop: stop(on: connection)
        case .ping: connection.push(.pong)
        default: break
        }
    }

    private func hello(_ hello: HostToBroker, afterSeq: Int64?, on connection: Connection, records: Bool = true) {
        enum Answer {
            case nothing, close, refuse(BrokerToHost), attached
        }
        let welcome = welcome
        let answer: Answer = state.withLock { state in
            if records { state.hellos.append(hello) }
            if state.holdsWelcome {
                state.heldHello = (hello, afterSeq, connection)
                return .nothing
            }
            if state.silentHellos > 0 {
                state.silentHellos -= 1
                return .nothing
            }
            if state.silentCloses > 0 {
                state.silentCloses -= 1
                return .close
            }
            if state.busyAnswers > 0 {
                state.busyAnswers -= 1
                return .refuse(.busy)
            }
            if let first = state.firstAnswer { return .refuse(first) }
            state.current?.end()
            state.current = connection
            let after = afterSeq.flatMap { $0 <= state.lastSeq ? $0 : nil } ?? 0
            var messages = [BrokerToHost.welcome(welcome)]
            if !state.holdsReplay { messages += state.journal.filter { Self.seq(of: $0) > after } }
            if let exit = state.exit { messages.append(.exited(exit, seq: state.lastSeq)) }
            messages.forEach(connection.push)
            if state.dropsAfterWelcome { connection.end() }
            return .attached
        }
        switch answer {
        case .nothing, .attached: break
        case .close: connection.end()
        case .refuse(let message):
            connection.push(message)
            connection.end()
        }
    }

    private func write(_ id: UUID, _ line: Data, on connection: Connection) {
        let (answer, drops) = state.withLock { state -> (BrokerToHost?, Bool) in
            state.receivedWrites.append((id, line))
            let drops = state.dropAfterWrites == state.receivedWrites.count
            if let refusal = state.refusal { return (.refused(id: id, reason: refusal), drops) }
            if state.applied[id] == nil {
                state.lastSeq += 1
                state.applied[id] = state.lastSeq
                state.appliedWrites.append(line)
                state.journal.append(.record(JournalRecord(seq: state.lastSeq, direction: .hostToAgent, at: Self.now, id: id, line: line)))
            }
            let seq = state.applied[id] ?? 0
            return (state.holdsWrites || drops ? nil : .written(id: id, seq: seq), drops)
        }
        if let answer { connection.push(answer) }
        if drops { connection.end() }
    }

    private func stop(on connection: Connection) {
        let ignored = state.withLock { state in
            state.receivedStops += 1
            return state.ignoresStops
        }
        if !ignored { exit(Self.requestedExit) }
    }

    private static func seq(of message: BrokerToHost) -> Int64 {
        switch message {
        case .record(let record): record.seq
        case .gap(_, let to): to
        case .dropped(let drop): drop.seq
        default: 0
        }
    }

    static func rec(_ seq: Int64, _ direction: JournalRecord.Direction, _ text: String, id: UUID? = nil) -> JournalRecord {
        JournalRecord(seq: seq, direction: direction, at: now, id: id, line: Data(text.utf8))
    }
}

/// A launcher whose program the test plays: it records each request and answers with a status.
final class RecordedLaunches: Sendable {
    private let state = Mutex<(requests: [BrokerLaunchRequest], results: [Result<Int32, TransportFailure>])>(([], []))

    var requests: [BrokerLaunchRequest] { state.withLock { $0.requests } }

    /// The results of the next launches, in order; after them every launch reports 0.
    func answer(_ results: [Result<Int32, TransportFailure>]) { state.withLock { $0.results = results } }

    var runner: BrokerLauncher.Runner {
        { [self] request in
            state.withLock { state in
                state.requests.append(request)
                return state.results.isEmpty ? .success(BrokerStatus.ok) : state.results.removeFirst()
            }
        }
    }
}

/// Reads a transport's events one at a time, so a test can say what it expects next.
final class EventReader: @unchecked Sendable {
    private var iterator: AsyncStream<TransportEvent>.AsyncIterator

    init(_ events: AsyncStream<TransportEvent>) {
        iterator = events.makeAsyncIterator()
    }

    func next() async -> TransportEvent? { await iterator.next() }

    /// Every event up to the end of the stream.
    func rest() async -> [TransportEvent] {
        var events: [TransportEvent] = []
        while let event = await iterator.next() { events.append(event) }
        return events
    }
}

extension ManualBrokerClock {
    /// Runs `work` and moves the clock on by `step` whenever something sleeps, until it is
    /// through. For waits that are a row of short sleeps, such as a backoff.
    func driving<Value: Sendable>(by step: Duration = .seconds(2), _ work: @escaping @Sendable () async -> Value) async -> Value {
        let done = Mutex(false)
        let task = Task {
            let value = await work()
            done.withLock { $0 = true }
            return value
        }
        while !done.withLock({ $0 }) {
            if sleepers > 0 { advance(by: step) }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return await task.value
    }
}

extension BrokerTransport.Limits {
    /// Every wait but the backoff is far away: a test that moves the clock through a
    /// backoff cannot run into one by accident.
    static var patient: BrokerTransport.Limits {
        var limits = BrokerTransport.Limits()
        limits.helloTimeout = .seconds(1_000_000)
        limits.replayTimeout = .seconds(1_000_000)
        limits.writeTimeout = .seconds(1_000_000)
        limits.stopMargin = .seconds(1_000_000)
        return limits
    }
}

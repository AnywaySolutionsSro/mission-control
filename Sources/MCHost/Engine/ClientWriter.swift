import Foundation
import MCProtocol
import MCSocket

/// The one writer of a control connection. Everything the host sends a client goes through
/// it: replies, the event stream, timeline and supervisor pushes, health, ports and pongs.
/// `OutboundScheduler` decides what is written next, so an approval or a pong overtakes
/// queued history and chunks, and a client that acknowledges (`LinkAck`) never has more than
/// a window of bytes on the way.
///
/// Three ways in, by who is producing:
/// - `push` never waits. A client that lets its lane overflow is cut off at once and
///   reconnects from a snapshot. The event stream, timeline and supervisor pushes, port
///   lists and the replies to every request but a slow one come this way, so none of them
///   ever waits for a slow client, and none is silently missing either.
/// - `send` waits while its lane is full. Only producers that may wait use it: the replies
///   to slow requests.
/// - `offer` and `answerPing` never wait and never cut off: the read loop uses them, so it
///   always goes on reading (the client's acknowledgements arrive there). Health samples
///   are offered to the push lane: one that finds it full is skipped.
actor ClientWriter {
    typealias Write = @Sendable (Data) async throws -> Void
    typealias Now = @Sendable () -> ContinuousClock.Instant

    /// The last word to a client whose window never opened again.
    static let outOfStep = "link out of step, reconnect"

    private let write: Write
    private let now: Now
    private let log: @Sendable (String) -> Void
    /// Told how many lines wait in the push lane whenever that changes (`ClientOutbox`).
    private let pushBacklog: @Sendable (Int) -> Void
    /// Closes the connection under the writer (`close()`): a write blocked on a client that
    /// takes nothing then fails, and `run()` returns.
    private let hangUp: @Sendable () async -> Void
    private var loggedDrift = false
    /// Whether the client announced `ClientFeature.structuredErrors` in its `hello`.
    private var structuredErrors = false
    private var scheduler = OutboundScheduler()
    private var closed = false
    private var finishing = false
    /// `run()` waiting for something it may write.
    private var idle: CheckedContinuation<Void, Never>?
    /// Senders waiting for room, by lane.
    private var waiting: [[CheckedContinuation<Void, Never>]] = OutboundScheduler.Lane.allCases.map { _ in [] }

    init(
        write: @escaping Write, now: @escaping Now = { ContinuousClock.now },
        log: @escaping @Sendable (String) -> Void,
        pushBacklog: @escaping @Sendable (Int) -> Void,
        hangUp: @escaping @Sendable () async -> Void = {}
    ) {
        self.write = write
        self.now = now
        self.log = log
        self.pushBacklog = pushBacklog
        self.hangUp = hangUp
    }

    /// Bytes written and not yet acknowledged (all bytes written, for an older client).
    var inFlight: Int64 { scheduler.inFlight }
    /// The window in bytes, or nil for a client that has not acknowledged anything.
    var windowBytes: Int? { scheduler.window?.bytes }

    /// From now on, errors go out as `ServerMessage.failure` (the client announced
    /// `ClientFeature.structuredErrors`); until then, as plain `ServerMessage.error`.
    func useStructuredErrors() {
        structuredErrors = true
    }

    /// From now on, a line longer than the link's piece size outside the event stream goes
    /// in pieces (the client announced `ClientFeature.lineParts`). The scheduler cuts a line
    /// when it is next to go (`OutboundScheduler.cutsLongLines`).
    func useLineParts() {
        scheduler.cutsLongLines = true
    }

    /// From now on, on a slow link, lines are admitted by time and cut to the link (the
    /// client announced `ClientFeature.adaptiveAck`, so it acknowledges in small steps).
    func useAdaptiveAck() {
        scheduler.adaptsToSlowLinks = true
    }

    /// `message` as one line, in the form this client reads errors in.
    private func line(_ message: ServerMessage) -> Data? {
        ControlServer.encode(message.forClient(structuredErrors: structuredErrors))
    }

    /// Queues `message` in its lane, waiting while that lane is full. False when the
    /// message cannot be encoded within the line cap or the connection is ending. True
    /// means queued, not written: a failed write ends `run()`.
    @discardableResult
    func send(_ message: ServerMessage, lane: OutboundScheduler.Lane? = nil) async -> Bool {
        let lane = lane ?? message.lane
        guard let line = line(message) else { return false }
        while !closed, !finishing, !scheduler.hasRoom(in: lane) {
            await withCheckedContinuation { waiting[lane.rawValue].append($0) }
        }
        return enqueue(line, of: message, in: lane)
    }

    /// `send` without waiting: false also when the lane is full.
    @discardableResult
    func offer(_ message: ServerMessage, lane: OutboundScheduler.Lane? = nil) -> Bool {
        let lane = lane ?? message.lane
        guard let line = line(message), scheduler.hasRoom(in: lane) else { return false }
        return enqueue(line, of: message, in: lane)
    }

    /// Queues `message` without waiting, or cuts the client off: a message that does not
    /// fit its lane (or the line cap) ends the connection, so the client starts again from
    /// a snapshot instead of missing something. False when the connection is ending.
    @discardableResult
    func push(_ message: ServerMessage, lane: OutboundScheduler.Lane? = nil) -> Bool {
        if offer(message, lane: lane) { return true }
        close()
        return false
    }

    /// Queues the line of `message`. In the push lane it is squashed into what waits there
    /// (`OutboxSquash`). A long line takes one place in its lane, also once it is cut.
    private func enqueue(_ line: Data, of message: ServerMessage, in lane: OutboundScheduler.Lane) -> Bool {
        guard !closed, !finishing else { return false }
        if lane == .push {
            scheduler.enqueue(squashing: message, line: line, in: lane, encode: self.line)
        } else {
            scheduler.enqueue(line, in: lane)
        }
        pushBacklog(scheduler.count(in: .push))
        wake()
        return true
    }

    /// Answers a ping ahead of everything queued, and takes the acknowledgement its nonce
    /// may carry (`LinkAck`).
    func answerPing(_ nonce: Int64) {
        guard !closed, !finishing, let line = ControlServer.encode(.pong(nonce: nonce)) else { return }
        let received = LinkAck.received(in: nonce)
        if let received {
            acknowledge(received)
        }
        if scheduler.answersPing(acknowledging: received != nil, at: now()) {
            scheduler.enqueuePong(line)
        }
        wake()
    }

    /// Takes an acknowledgement, and notices when the two sides no longer agree on what
    /// arrived: a count beyond what was written is logged once (flow control is then off
    /// for this connection), and a window that never opens again ends the connection with
    /// an error, so the client reconnects with both counts at zero.
    private func acknowledge(_ received: Int64) {
        if scheduler.acknowledge(received, at: now()) == .clamped, !loggedDrift {
            loggedDrift = true
            log("link: a client acknowledged \(received) bytes of \(scheduler.written) written; its count is off, flow control is off for this connection")
        }
        if scheduler.isMute {
            log("link: a client's window stayed shut through \(OutboundScheduler.stalledPingLimit) acknowledgements; ending the connection so it starts over")
            // With a last word: the client then counts this as a failed link and backs off,
            // instead of coming straight back into the same state.
            finish(with: .error(Self.outOfStep))
        }
    }

    /// Writes until the connection ends: a failed write, `close()`, or `finish` once its
    /// last line is out.
    func run() async {
        while !closed {
            guard let line = scheduler.next() else {
                if finishing { break }
                await withCheckedContinuation { idle = $0 }
                continue
            }
            releaseRoom()
            pushBacklog(scheduler.count(in: .push))
            do {
                try await write(line)
            } catch {
                break
            }
        }
        end()
    }

    /// Ends the connection in order: what is queued is dropped, `final` (the reason, if any)
    /// is written, and `run()` returns.
    func finish(with final: ServerMessage? = nil) {
        guard !closed, !finishing else { return }
        finishing = true
        scheduler.finish(with: final.flatMap(line))
        releaseEveryone()
    }

    /// Ends the connection now: waiting senders get false, and the connection is closed
    /// (`hangUp`), so a write blocked on a client that takes nothing ends too and its slot is
    /// let go (Z3 M-10). While `finish` is writing its last line this does nothing: `run()`
    /// ends by itself, or when the socket closes.
    func close() {
        guard !finishing, !closed else { return }
        end()
        let hangUp = hangUp
        Task { await hangUp() }
    }

    private func end() {
        closed = true
        releaseEveryone()
    }

    private func wake() {
        idle?.resume()
        idle = nil
    }

    private func releaseRoom() {
        for lane in OutboundScheduler.Lane.allCases where scheduler.hasRoom(in: lane) {
            waiting[lane.rawValue].forEach { $0.resume() }
            waiting[lane.rawValue] = []
        }
    }

    private func releaseEveryone() {
        waiting.joined().forEach { $0.resume() }
        waiting = waiting.map { _ in [] }
        wake()
    }
}

extension ServerMessage {
    /// Where the writer queues this message. Events must keep their order among themselves
    /// (a client drops an event whose seq is not above the last), so the whole stream is
    /// one lane; they are small, and decisions are among them.
    var lane: OutboundScheduler.Lane {
        switch self {
        case .event: .urgent
        case .artifactChunk, .fileChunk, .fileDiff, .projectLogo, .projectLogoCandidates: .bulk
        default: .normal
        }
    }

    /// The lane for a message that must not wait: events keep to their own lane and their
    /// order, everything else goes to `lane`.
    func pushLane(_ lane: OutboundScheduler.Lane) -> OutboundScheduler.Lane {
        self.lane == .urgent ? .urgent : lane
    }
}

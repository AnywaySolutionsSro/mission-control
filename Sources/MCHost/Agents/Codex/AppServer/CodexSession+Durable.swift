import CryptoKit
import Foundation
import MCProtocol

/// A place in the journal at which the session was at rest, and how many events it had
/// emitted by then.
struct CodexRestPoint: Sendable, Equatable {
    let seq: Int64
    let emitted: Int
}

/// The most recent ids of a kind, in the order they came.
struct CodexRecentIds: Sendable {
    let limit: Int
    private(set) var all: [String] = []
    private var known: Set<String> = []

    init(limit: Int) {
        self.limit = limit
    }

    func contains(_ id: String) -> Bool {
        known.contains(id)
    }

    mutating func insert(_ id: String) {
        guard known.insert(id).inserted else { return }
        all.append(id)
        if all.count > limit { known.remove(all.removeFirst()) }
    }

    mutating func remove(_ id: String) {
        guard known.remove(id) != nil else { return }
        all.removeAll { $0 == id }
    }
}

/// What a session does differently when its process runs under a broker (`DurableTransport`,
/// spec §6a): the process outlives the host, and the link to it may drop and come back.
///
/// - **Writes carry an id** that is the same whenever the same thing is written again, so
///   the broker applies it once: after a timeout, a reconnect or a restart of the app.
/// - **The transport's deadline is the deadline.** It reconnects and waits out a busy
///   broker; the session sets no shorter one, repeats a write that timed out under its id,
///   and never stops a process because a write was late.
/// - **The session can let go** (`detach`) without ending anything, and an end of the
///   stream without `exited` is not an exit.
/// - **The session owns the pin** of its handshake, and knows where the journal may be cut.
extension CodexSession {
    /// How often a write that timed out is tried, in all.
    static let durableWriteTries = 3
    /// An `AgentNotice.warning` code: the journal was full in the middle of a turn and was
    /// cut there, so a restore from it would not show all of that turn.
    static let journalCutWarning = "journal-cut"

    // MARK: Writes

    /// The id a line goes out under when the caller names none.
    /// - A request of Octopod's: made from its JSON-RPC id, which no restore reuses.
    /// - An answer or a refusal: made from the id of app-server's request and a digest of
    ///   that request's line. Every host that read the line makes the same id, and the
    ///   answer to a later request under the same JSON-RPC id is another write.
    /// - A notification (`initialized`): made from its method.
    ///
    /// A message is not among these: `send` writes it under the id the client gave it.
    func writeId(of message: JSONRPCMessage) -> UUID {
        switch message {
        case .request(let id, _, _): return Self.derivedId("request", Self.idText(id), "")
        case .notification(let method, _): return Self.derivedId("notification", method, "")
        case .result, .error:
            let id = message.answeredId.map(Self.idText) ?? ""
            return Self.derivedId("answer", id, requestDigests.value(id) ?? "")
        }
    }

    /// A JSON-RPC id as text, numbers and strings apart: what `CodexEventMapper.requestKey`
    /// gives for an id it shows.
    static func idText(_ id: JSONRPCID) -> String {
        switch id {
        case .number(let number): String(number)
        case .string(let text): CodexEventMapper.stringIdPrefix + text
        }
    }

    /// The SHA-256 of a line, as hex.
    static func digest(of line: Data) -> String {
        SHA256.hash(data: line).map { String(format: "%02x", $0) }.joined()
    }

    /// A UUID (version 5 in form) from a SHA-256 of the parts: the same parts, the same id.
    static func derivedId(_ kind: String, _ id: String, _ salt: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("octopod:codex:\(kind):\(salt):\(id)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// Writes one line under `id`, with the transport's own deadline.
    /// - `ETIMEDOUT`: the broker may have the line. It is written again under the same id,
    ///   `durableWriteTries` times in all, then `timedOut("write")`. The session goes on.
    /// - A refusal: nothing reached the process. `refused(<why>)`.
    /// - `notRunning`: the link or the process is gone, and whether the line was journaled
    ///   is not known. A caller that repeats the call repeats the id.
    func write(
        _ line: Data, id: UUID, named name: String, to durable: any DurableTransport, tries: Int = 1
    ) async throws(AgentFailure) {
        do throws(TransportFailure) {
            try await durable.write(line, id: id)
        } catch {
            guard error == .writeFailed(errno: ETIMEDOUT), tries < Self.durableWriteTries else {
                note("write failed: \(name)")
                throw Self.failure(ofWrite: error)
            }
            note("write repeated: \(name)")
            try await write(line, id: id, named: name, to: durable, tries: tries + 1)
        }
    }

    /// What a failed write under a broker means to the caller.
    static func failure(ofWrite error: TransportFailure) -> AgentFailure {
        switch error {
        case .writeFailed(ETIMEDOUT), .writeFailed(EALREADY): .timedOut(writeStep)
        case .writeFailed(ENOSPC): .refused("disk full")
        case .writeFailed(EDQUOT): .refused("journal full")
        case .writeFailed(EPIPE): .refused("input closed")
        case .writeFailed(EAGAIN): .refused("not reading")
        case .writeFailed: .refused("write failed")
        case .lineTooLong: .refused("line too long")
        default: .notRunning
        }
    }

    /// True when a write that failed with `error` may still reach the process.
    func mayHaveLanded(_ error: AgentFailure) -> Bool {
        error == .timedOut(Self.writeStep) || (durable != nil && error == .notRunning)
    }

    /// `AgentSession.mayHaveReached`: what `mayHaveLanded` says.
    public func mayHaveReached(after failure: AgentFailure) async -> Bool {
        mayHaveLanded(failure)
    }

    // MARK: Letting go

    /// Ends the session and leaves its process running under its broker: for an app that
    /// quits or is updated. The events end without `exited`, every waiting call fails with
    /// `notRunning`, and nothing is interrupted, answered or withdrawn. A later host
    /// attaches and restores. Safe to call at any time and more than once.
    ///
    /// A process that is not under a broker cannot outlive this host: for it this is `stop()`.
    public func detach() async {
        guard let durable else {
            _ = await stop()
            return
        }
        _ = await shutdown { await self.release(durable) }
    }

    private func release(_ durable: any DurableTransport) async -> AgentExit {
        drain()
        await durable.detach()
        // The stream ends without `exited`, and the reading task lets go.
        await pump?.value
        return letGo(lost: false)
    }

    /// The consumer of `events` went away.
    func abandoned() async {
        guard durable != nil else {
            _ = await halt(interruptFirst: false, grace: Self.stopGrace)
            return
        }
        await detach()
    }

    /// The session ends and its process does not, as far as this host knows: every waiter
    /// fails and the events end **without** `exited`, because nothing was seen to exit.
    /// Nothing is withdrawn: a request that was open is still open in the process. `lost`
    /// (the broker was lost; the host did not let go by itself) is told to the user first.
    /// Returns what `stop()` returns then, which is not an exit that happened.
    @discardableResult
    func letGo(lost: Bool) -> AgentExit {
        if let exit { return exit }
        guard !released else { return Self.lostExit }
        released = true
        phase = .ended
        shown = [:]
        startingTurnId = nil
        unsentReplies = []
        expireJournaled(with: failure ?? .notRunning)
        journalWatch?.cancel()
        gapWatch?.cancel()
        correlator.failAll(failure ?? .notRunning)
        if lost { publish([.notice(.warning(Self.brokerLostWarning))]) }
        queue.finish()
        // Whoever waited to send finds the session ended.
        for sender in waitingSenders { sender.resume() }
        waitingSenders = []
        note(lost ? "broker lost" : "detached")
        return Self.lostExit
    }

    /// The stream says the process exited. Under a broker that is gone, the crash a journal
    /// without an exit ends with means "no exit was recorded", not "the process was seen to
    /// end": the session lets go as for a lost broker, and nothing is withdrawn. Any other
    /// exit is the process's end.
    func processExited(_ exit: AgentExit) async {
        guard let durable, exit == Self.lostExit, await durable.failure() == .gone else {
            ended(exit)
            return
        }
        letGo(lost: true)
    }

    /// Why the broker of the process was never reached, or was lost; nil while all is well,
    /// and for a process of this host's own.
    public func brokerFailure() async -> BrokerFailure? {
        await durable?.failure()
    }

    // MARK: The journal

    /// The handshake is done: the journal keeps it for good, and the session listens for a
    /// journal that is full and for lines the stream skips. `seq` is where a fold found the
    /// handshake to end; nil is "what was read so far", after a live handshake, whose last
    /// event is `catalog` (`CodexLaunch.endsHandshake`).
    func secure(through seq: Int64?) async {
        guard let durable, phase == .running else { return }
        if journalWatch == nil {
            journalWatch = Task { [weak self] in
                for await state in durable.degradation {
                    await self?.tellPause(state)
                    await self?.degraded(state)
                }
            }
            gapWatch = Task { [weak self] in
                for await gap in durable.gaps {
                    await self?.skipped(live: gap)
                }
            }
        }
        if let seq {
            await durable.pin(through: seq)
        } else {
            await durable.pin(through: await durable.position())
        }
    }

    /// The live stream skipped lines of the process: streamed pieces the broker's ring
    /// dropped before this host read them. They are counted for the log and nothing is
    /// said: every piece names its item, so a later piece is never put into another row,
    /// and the complete item that follows replaces what the pieces built.
    func skipped(live gap: ClosedRange<Int64>) {
        guard gap.upperBound > foldedThrough else { return }
        count("gap")
    }

    /// True when the journal may be cut at this moment: a restore from what is kept would
    /// then begin at a session at rest. False while
    /// - a turn runs, or a message was written whose turn has not begun;
    /// - a request of app-server's is open, or its answer is being written;
    /// - a refusal waits to be written or is owed: its request is in the journal, its
    ///   answer not yet;
    /// - a request of Octopod's, or of an earlier host, has no answer yet.
    var mayCheckpoint: Bool {
        phase == .running && currentTurnId == nil && !awaitingOwnTurn && mapper.open.isEmpty && answering.isEmpty
            && unsentReplies.isEmpty && owed.isEmpty && correlator.isEmpty && journaled.isEmpty
    }

    /// Notes where in the journal the requests of app-server's are that have no answer in
    /// it yet: the open ones, the ones being answered, and the ones whose refusal is owed or
    /// waits to be written. One that is new since the last line is at `seq`; one that has its
    /// answer is forgotten.
    func place(openRequestsAt seq: Int64) {
        let refused = (owed + unsentReplies).compactMap(\.answeredId).map(Self.idText)
        let open = Set(mapper.open.map(\.key)).union(answering.keys).union(refused)
        openSeqs = openSeqs.filter { open.contains($0.key) }
        for key in open where openSeqs[key] == nil { openSeqs[key] = seq }
    }

    /// After a line was handled and before the next is asked for. The transport's position
    /// is then exactly that line. When the session is at rest, this is a place the journal
    /// may be cut at. While the journal is full, it is cut again as far as it may be.
    func lineHandled() async {
        guard let durable else { return }
        let seq = await durable.position()
        handledSeq = max(handledSeq, seq)
        place(openRequestsAt: seq)
        if mayCheckpoint { rest = CodexRestPoint(seq: seq, emitted: emitted) }
        if journalIsFull { await cutFull(durable) }
    }

    /// A request of app-server's got its answer (the user's, or a refusal that was
    /// written): while the journal is full, it may be cut further now.
    func floorMoved() async {
        guard journalIsFull, let durable else { return }
        place(openRequestsAt: handledSeq)
        await cutFull(durable)
    }

    /// Cuts the journal at the last place the session was at rest. For the host, once it
    /// has stored what it took from `events`. It is refused (false):
    /// - while the consumer has not taken every event up to that place, because a crash
    ///   would then lose them for good;
    /// - while the session does not run, a refusal is owed or waits to be written, or
    ///   something Octopod wrote has no answer yet (a request, or a message whose turn has
    ///   not begun);
    /// - when there is nothing new to cut, or no broker.
    public func checkpoint() async -> Bool {
        guard let durable, phase == .running, owed.isEmpty, unsentReplies.isEmpty, correlator.isEmpty, journaled.isEmpty,
              !awaitingOwnTurn, let rest, rest.seq > cutThrough, emitted - queue.count >= rest.emitted
        else { return false }
        cutThrough = rest.seq
        await durable.checkpoint(through: rest.seq)
        return true
    }

    /// What the broker says of its journal, told to the host as it is (`AgentNotice.paused`):
    /// a full disk pauses the session for the user. Nothing is told once it does not run.
    func tellPause(_ state: BrokerDegradation?) {
        guard phase == .running else { return }
        publish([.notice(.paused(SessionPause(state)))])
    }

    /// What the broker says of its journal. While it is full it reads the process no more,
    /// so the journal is cut at once, and again after every line while it stays full.
    func degraded(_ state: BrokerDegradation?) async {
        journalIsFull = state == .journalFull
        guard journalIsFull, let durable else { return }
        await cutFull(durable)
    }

    /// Cuts a full journal as far as it may be cut: at the last place of rest when that is
    /// new, else at the last line this session handled (never at one the transport has read
    /// ahead), and never at or past the oldest request of app-server's that has no answer
    /// in the journal, whose line a restore needs to show or refuse it. A cut that is not at a place of
    /// rest goes through a turn: a restore from it would not show all of that turn, and the
    /// user is told, once (`journal-cut`).
    private func cutFull(_ durable: any DurableTransport) async {
        guard phase == .running else { return }
        let resting = rest.flatMap { $0.seq > cutThrough ? $0.seq : nil }
        let wanted = resting ?? handledSeq
        let target = openSeqs.values.min().map { min(wanted, $0 - 1) } ?? wanted
        guard target > cutThrough else { return }
        cutThrough = target
        if target != resting, !toldJournalCut {
            toldJournalCut = true
            publish([.notice(.warning(Self.journalCutWarning))])
        }
        await durable.checkpoint(through: target)
    }
}

/// `detach()`, `checkpoint()` and `brokerFailure()` are what the engine asks of any session
/// that may run under a broker (`Sources/MCHost/Drive/DurableSession.swift`).
extension CodexSession: DurableSession {}

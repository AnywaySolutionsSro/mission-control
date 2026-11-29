import Foundation
import MCProtocol

/// Restoring a session whose process outlived the app (spec §6a.2, R22).
///
/// The session's broker journals every line of the process (`in`) and every line written to
/// it (`out`). A host that attaches later gets them as a `TransportReplay`, and the session
/// folds them in order instead of shaking hands:
/// - an `in` record goes the way a live line goes, with the record's own time;
/// - an `out` record is "this was already written": the id of a request of Octopod's is
///   never used again, a message's id is one of this session's, and the answer to a request
///   of the CLI's closes that request.
///
/// A restore writes nothing while it folds. Afterwards `start()` may write one kind of line:
/// the "no" to a request that this host cannot show (a subtype Octopod does not handle, a
/// second request under an open id, one past the bound) and that the journal holds no answer
/// to. The CLI still waits on it, and no host will ever have a card for it. It is not an
/// answer on the user's behalf: it never is an allow, and an `out` record never opens
/// anything. A request that is open at the end is shown as it was, and waits for `answer`.
///
/// Every record is untrusted, the `out` ones too: the journal is a file. All of a replay's
/// events are queued at once, without waiting for the consumer: nothing reads them before
/// `start()` returns. What that holds is bounded by what the broker keeps of a journal.
extension ClaudeSession {
    /// `handshakeFailed`'s text for a replay that holds no accepted `initialize` reply.
    static let noHandshake = "journal has no handshake"
    /// `timedOut`'s text for a replay the transport did not hand over in time.
    static let replayStep = "replay"
    /// `launchFailed`'s text when the broker of the process could not be reached.
    static let brokerStep = "broker"
    /// An `AgentNotice.warning` code: lines of the process are gone for good, so what is
    /// shown is not all it wrote.
    static let incompleteHistoryWarning = "history-incomplete"

    /// One thing a replay says, at its place in the journal.
    private enum Step {
        case record(JournalRecord), gap(ClosedRange<Int64>), drop(JournalDrop)

        /// Where it begins, and the last number it covers.
        var bounds: (first: Int64, last: Int64) {
            switch self {
            case .record(let record): (record.seq, record.seq)
            case .gap(let range): (range.lowerBound, range.upperBound)
            case .drop(let drop): (drop.seq, drop.seq)
            }
        }
    }

    /// Folds `replay` into a session that was never started, and ends it: for a journal read
    /// from disk, whose process nobody is attached to. The events say what the session was
    /// when the journal stopped. With an exit in the journal, `exited` is the last of them.
    /// Without one nothing was seen to end: the events end with `broker-lost` and without
    /// `exited`, and nothing is withdrawn. The transport is never touched: nothing is
    /// started, written or stopped.
    ///
    /// Throws `refused("already started")` for a session that was started or restored
    /// before, and changes nothing then. Throws what `fold` throws after ending the session.
    func restore(from replay: TransportReplay) async throws(AgentFailure) {
        guard phase == .idle else { throw .refused("already started") }
        phase = .starting
        defer { letGo(lost: true) }
        do {
            try fold(replay)
        } catch {
            note("restore failed: \(Self.code(of: error))")
            throw error
        }
    }

    /// The transport's replay, when it attached to a process that was already running; nil
    /// for a fresh launch. A `stop()` that came meanwhile stands: `notRunning`. A transport
    /// that is not a broker's has `requestTimeout` of real time to hand it over
    /// (`timedOut("replay")`).
    func journaled() async throws(AgentFailure) -> TransportReplay? {
        guard let replaying = transport as? any ReplayingTransport else { return nil }
        guard let durable else {
            let outcome = await BoundedWork.run(within: requestTimeout) { await replaying.replay() }
            guard !isStopping else { throw .notRunning }
            guard case .finished(let replay) = outcome else { throw .timedOut(Self.replayStep) }
            return replay
        }
        // A broker's transport bounds its own attach (retries, a busy broker's 30 s, the
        // replay): a shorter wait here would give up a session that is about to arrive.
        let replay = await durable.replay()
        guard !isStopping else { throw .notRunning }
        // No replay and a failure: the broker was never reached, so there is nobody to
        // shake hands with.
        if replay == nil, await durable.failure() != nil { throw .launchFailed(Self.brokerStep) }
        return replay
    }

    /// Folds `replay` into a session that is starting, without a suspension: no call and no
    /// live line comes between two records.
    ///
    /// - Records are folded in sequence order, each number once: a repeat is skipped.
    /// - A gap is what a checkpoint or the ring of streamed pieces dropped. Nothing is
    ///   shown for it (see `skipped`).
    /// - A dropped line is shown where it was, as a live one is (`oversizedLine`). The first
    ///   dropped line, or else an exit that lost lines, also raises `history-incomplete`.
    /// - An exit in the replay ends the session: `exited` is its last event.
    /// - Refusals the journal holds no answer to are kept in `owed`, for `settle`.
    ///
    /// Throws what stopped the session while folding (an API key, bypass, another
    /// conversation), why the journaled `initialize` reply is not accepted, or
    /// `handshakeFailed("journal has no handshake")`. It stops nothing itself.
    ///
    /// `gone` is the transport's word that the broker is gone. A replay without an exit is
    /// then all there will ever be: nothing was seen to end, and the session lets go. An exit
    /// the journal recorded, a crash too, ends the session as always.
    func fold(_ replay: TransportReplay, gone: Bool = false) throws(AgentFailure) {
        restoring = true
        defer { restoring = false }
        var folded: Int64 = 0
        var highest: Int64 = 0
        for step in Self.steps(of: replay) {
            highest = max(highest, step.bounds.last)
            switch step {
            case .record(let record) where record.seq > folded:
                folded = record.seq
                foldingSeq = record.seq
                let wasShaken = phase == .running, sawBefore = sawInit
                fold(record)
                // Where the handshake ends, for the pin: at the accepted reply, or for a
                // fork at its first `system/init`, which names its conversation.
                if !wasShaken, phase == .running { pinSeq = record.seq }
                if launchedConversation == nil, !sawBefore, sawInit { pinSeq = record.seq }
            case .record: count("replay-repeated")
            case .gap: skipped()
            case .drop(let drop): dropped(bytes: drop.bytes)
            }
        }
        // A request an earlier host sent may be among what is gone. Each took a number of
        // the journal, so no id it could have had is above the highest one.
        correlator.reserve(through: UInt64(max(highest, 0)))
        replayEnd = highest
        let lost = replay.exit?.lost ?? 0
        note("restored: records=\(replay.records.count) gaps=\(replay.gaps.count) drops=\(replay.drops.count) lost=\(lost)")
        let shaken = phase == .running
        if let exit = replay.exit {
            ended(exit)
        } else if gone {
            letGo(lost: true)
        }
        if let failure { throw failure }
        if let handshakeRefusal { throw handshakeRefusal }
        guard shaken else { throw .handshakeFailed(Self.noHandshake) }
        // The journal ends at a session at rest: it may be cut up to here.
        if mayCheckpoint { rest = RestPoint(seq: highest, emitted: emitted) }
        unplaced = []
    }

    /// Records, gaps and drops by where they begin. The transport hands each list over in
    /// order; sorting again costs little and makes the fold independent of that.
    private static func steps(of replay: TransportReplay) -> [Step] {
        let steps = replay.records.map(Step.record) + replay.gaps.map(Step.gap) + replay.drops.map(Step.drop)
        return steps.enumerated()
            .sorted { ($0.element.bounds.first, $0.offset) < ($1.element.bounds.first, $1.offset) }
            .map(\.element)
    }

    private func fold(_ record: JournalRecord) {
        switch record.direction {
        case .agentToHost: received(record.line, at: record.at)
        case .hostToAgent: wrote(record.line)
        }
    }

    /// A line an earlier host wrote to the process. It is read with the decoder of the
    /// process's own lines, so its ids are bounded and checked the same way. Anything that
    /// is not one of the three kinds below is counted and changes nothing.
    private func wrote(_ line: Data) {
        switch ClaudeInbound.decode(line) {
        case .controlRequest(let id, let request)?:
            correlator.reserve(id)
            // Only the answer to the first `initialize` is the handshake's.
            if handshakeId == nil, request == .other(subtype: ClaudeOutbound.initialize.name) { handshakeId = id }
            if request == .other(subtype: ClaudeOutbound.cancelAsyncMessage(UUID()).name) { cancelRequested(id, line) }
        case .user(let message)?:
            guard let id = message.uuid.flatMap(UUID.init(uuidString:)) else { return count("replay-unread") }
            sent.insert(id)
            awaitAck(of: id)
            // As `send` does: a clear that starts a turn may be answered by an init that
            // names a new conversation.
            if !mapper.turnIsRunning, !awaitingTurn, isClear(Self.text(of: message)) { wroteClear = true }
            awaitingTurn = !mapper.turnIsRunning
        case .controlResponse(let id, _)?:
            // Whatever the answer said, the request has one: it is no longer open, and owes
            // no refusal.
            open[id] = nil
            mapper.resolved(AgentRequestID(raw: id))
            owed[id] = nil
            pendingRefusals.remove(id)
            places[id] = nil
            closed.insert(id)
        default:
            count("replay-unread")
        }
    }

    /// An earlier host asked the CLI to give a queued message back. When the answer says it
    /// did, the message is `dropped`, as `cancelInput` reports it; the answer may be further
    /// on in the journal, or come live after the restore. Only a message of this session's
    /// counts, and at most as many requests as can be open at once are remembered.
    private func cancelRequested(_ id: String, _ line: Data) {
        guard cancelling.count < ControlCorrelator.maxPending,
              let message = (try? JSONDecoder().decode(JSONValue.self, from: line))?["request"]?["message_uuid"]?.stringValue
                  .flatMap(UUID.init(uuidString:)),
              sent.contains(message)
        else { return count("replay-unread") }
        cancelling[id] = message
    }

    /// The text of a message Octopod wrote: its text blocks, joined.
    private static func text(of message: ClaudeMessage) -> String {
        message.content.compactMap { block -> String? in
            if case .text(let text) = block { text } else { nil }
        }.joined(separator: "\n")
    }

    /// Lines are missing here. What a checkpoint cut was a session at rest, and what the
    /// ring dropped the complete line repeats, so nothing is shown. Three things follow:
    /// - the first `system/init` may be among them, so the next one is not held to the
    ///   launched conversation (the host that read the first one did that);
    /// - a streamed piece that names no message belongs to none until the next
    ///   `message_start`;
    /// - the answer to a cancel an earlier host asked for may be among them, so none is
    ///   waited for any more.
    func skipped() {
        count("gap")
        sawInit = true
        cancelling = [:]
        mapper.skipped()
    }
}

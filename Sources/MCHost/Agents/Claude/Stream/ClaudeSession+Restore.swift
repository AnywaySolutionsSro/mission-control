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
/// A restore writes nothing while it folds. The one thing it may write afterwards is the
/// "no" to a request that nobody was shown and that the journal holds no answer to: the CLI
/// still waits on it. It never writes an allow, and an `out` record never opens anything.
/// A request that is open at the end is shown as it was, and waits for `answer`.
///
/// Every record is untrusted, the `out` ones too: the journal is a file. All of a replay's
/// events are queued at once, without waiting for the consumer: nothing reads them before
/// `start()` returns. What that holds is bounded by what the broker keeps of a journal.
extension ClaudeSession {
    /// `handshakeFailed`'s text for a replay that holds no accepted `initialize` reply.
    static let noHandshake = "journal has no handshake"
    /// `timedOut`'s text for a replay the transport did not hand over in time.
    static let replayStep = "replay"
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

    /// Restores a session that was never started from `replay` alone: for a journal read
    /// from disk, whose process nobody is attached to. `start()` does the same with its
    /// transport's replay and then reads the live stream. Throws `refused("already started")`
    /// for a session that was started or restored before, and changes nothing then. On any
    /// other failure the session is stopped before this throws.
    func restore(from replay: TransportReplay) async throws(AgentFailure) {
        guard phase == .idle else { throw .refused("already started") }
        phase = .starting
        do {
            try fold(replay)
        } catch {
            await refuseStart(error)
            throw error
        }
    }

    /// The transport's replay, when it attached to a process that was already running; nil
    /// for a fresh launch. Waits at most `requestTimeout` of real time for it, then throws
    /// `timedOut("replay")`. A `stop()` that came meanwhile stands: `notRunning`.
    func journaled() async throws(AgentFailure) -> TransportReplay? {
        guard let replaying = transport as? any ReplayingTransport else { return nil }
        let outcome = await BoundedWork.run(within: requestTimeout) { await replaying.replay() }
        guard !isStopping else { throw .notRunning }
        switch outcome {
        case .finished(let replay): return replay
        case .late: throw .timedOut(Self.replayStep)
        }
    }

    /// Folds `replay` into a session that is starting, without a suspension: no call and no
    /// live line comes between two records.
    ///
    /// - Records are folded in sequence order, each number once: a repeat is skipped.
    /// - A gap is what a checkpoint or the ring of streamed pieces dropped. Nothing is
    ///   shown for it (see `skipped`).
    /// - A dropped line is shown where it was, as a live one is (`oversizedLine`). Any
    ///   dropped line, and an exit that lost lines, also raise `history-incomplete`, once.
    /// - An exit in the replay ends the session: `exited` is its last event.
    ///
    /// Throws what stopped the session while folding (an API key, bypass, another
    /// conversation, too many unanswered requests), why the journaled `initialize` reply is
    /// not accepted, or `handshakeFailed("journal has no handshake")`.
    func fold(_ replay: TransportReplay) throws(AgentFailure) {
        restoring = true
        defer { restoring = false }
        var folded: Int64 = 0
        var highest: Int64 = 0
        for step in Self.steps(of: replay) {
            highest = max(highest, step.bounds.last)
            switch step {
            case .record(let record) where record.seq > folded:
                folded = record.seq
                fold(record)
            case .record: count("replay-repeated")
            case .gap(let range): skipped(range)
            case .drop(let drop):
                count("oversized")
                emit([.notice(.oversizedLine(max(0, drop.bytes)))])
            }
        }
        // A request an earlier host sent may be among what is gone. Each took a number of
        // the journal, so no id it could have had is above the highest one.
        correlator.reserve(through: UInt64(max(highest, 0)))
        let lost = replay.exit?.lost ?? 0
        if !replay.drops.isEmpty || lost > 0 { emit([.notice(.warning(Self.incompleteHistoryWarning))]) }
        note("restored: records=\(replay.records.count) gaps=\(replay.gaps.count) drops=\(replay.drops.count) lost=\(lost)")
        let shaken = phase == .running
        if let exit = replay.exit { ended(exit) }
        if let failure { throw failure }
        if let handshakeRefusal { throw handshakeRefusal }
        guard shaken else { throw .handshakeFailed(Self.noHandshake) }
        // What the journal holds no answer to is refused now. After an exit nobody waits.
        if phase == .running { refuse() }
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
        case .user(let message)?:
            guard let id = message.uuid.flatMap(UUID.init(uuidString:)) else { return count("replay-unread") }
            sent.insert(id)
            awaitingTurn = !mapper.turnIsRunning
        case .controlResponse(let id, _)?:
            // Whatever the answer said, the request is no longer open, and owes no refusal.
            open[id] = nil
            mapper.resolved(AgentRequestID(raw: id))
            refusals.removeAll { $0.id == id }
        default:
            count("replay-unread")
        }
    }

    /// Lines are missing here. What a checkpoint cut was a session at rest, and what the
    /// ring dropped the complete line repeats, so nothing is shown. Three things follow:
    /// - the first `system/init` may be among them, so the next one is not held to the
    ///   launched conversation (the host that read the first one did that);
    /// - a streamed piece that names no message belongs to none until the next
    ///   `message_start`;
    /// - a notice row made from here on is numbered above the gap.
    private func skipped(_ range: ClosedRange<Int64>) {
        count("replay-gap")
        sawInit = true
        mapper.skipped(upTo: Int(clamping: range.upperBound))
    }
}

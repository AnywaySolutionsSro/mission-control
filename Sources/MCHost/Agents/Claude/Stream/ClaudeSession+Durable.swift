import CryptoKit
import Foundation
import MCProtocol

/// A place in the journal at which the session was at rest, and how many events it had
/// emitted by then.
struct RestPoint: Sendable, Equatable {
    let seq: Int64
    let emitted: Int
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
///
/// `ClaudeSession` is a `DurableSession`: `detach()`, `checkpoint()` and `brokerFailure()`
/// are what a host reaches without knowing the driver.
extension ClaudeSession {
    /// How often a write that timed out is tried, in all.
    static let durableWriteTries = 3
    /// An `AgentNotice.warning` code: the journal was full in the middle of a turn and was
    /// cut there, so a restore from it would not show all of that turn.
    static let journalCutWarning = "journal-cut"

    // MARK: Writes

    /// The id a write goes out under.
    /// - A message: the id the client gave it.
    /// - An answer: made from the id of the CLI's request and a digest of the request's
    ///   line. So every host answers one request under one id, and a later request that
    ///   uses the id again (another line) has another.
    /// - A control request of Octopod's: made from its request id, which no restore reuses.
    static func writeId(_ key: ClaudeOutbound.WriteKey, digest: String) -> UUID {
        switch key {
        case .message(let id): id
        case .answer(let request): derivedId("answer", request, digest)
        case .request(let id): derivedId("request", id, "")
        }
    }

    /// A UUID (version 5 in form) from a SHA-256 of the parts: the same parts, the same id.
    static func derivedId(_ kind: String, _ id: String, _ salt: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("octopod:\(kind):\(salt):\(id)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// A digest of one line of the process, as hex: the same bytes live and in a journal.
    static func digest(of line: Data) -> String {
        SHA256.hash(data: line).prefix(16).map { String($0 >> 4, radix: 16) + String($0 & 0x0F, radix: 16) }.joined()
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
        queue.drain()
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

    // MARK: The journal

    /// Ranges of a live stream that are remembered until the reader is past them.
    static let maxLiveGaps = 64

    /// Why the broker of the process was never reached or was lost; nil while all is well,
    /// and always for a process of the host's own. After `broker-lost` the host reads this,
    /// scans, and reaps the process by identity before it starts anything for the session.
    public func brokerFailure() async -> BrokerFailure? {
        await durable?.failure()
    }

    /// The handshake is done: the journal keeps it for good, and the session listens to its
    /// broker. `seq` is where a fold found the handshake to end; nil is "what was read so
    /// far", after a live handshake.
    func secure(through seq: Int64?) async {
        guard let durable, phase == .running else { return }
        if journalWatch == nil {
            journalWatch = Task { [weak self] in
                for await state in durable.degradation {
                    await self?.tellPause(state)
                    await self?.degraded(state == .journalFull)
                }
            }
            gapWatch = Task { [weak self] in
                for await gap in durable.gaps {
                    await self?.missing(gap)
                }
            }
        }
        if let seq {
            await durable.pin(through: seq)
        } else {
            await durable.pin(through: await durable.position())
        }
    }

    /// A range the stream does not hold. The replay's own were folded; a live one is kept
    /// until the reader is past it (`afterLine`).
    private func missing(_ gap: ClosedRange<Int64>) {
        guard gap.upperBound > replayEnd else { return }
        if liveGaps.count == Self.maxLiveGaps { liveGaps.removeFirst() }
        liveGaps.append(gap)
    }

    /// After a line was handled and before the next is asked for, the transport's position
    /// is exactly that line. It is asked for only when something needs it:
    /// - a request the line asked gets its place in the journal;
    /// - when the session is at rest, this is a place the journal may be cut at;
    /// - a live gap the reader is now past is treated as a replay's (`skipped`): nothing is
    ///   shown for it, and it is no loss of history;
    /// - while the broker's journal is full, it is cut again.
    func afterLine() async {
        guard let durable else { return }
        let atRest = mayCheckpoint
        guard atRest || journalIsFull || !unplaced.isEmpty || !liveGaps.isEmpty else { return }
        let mark = emitted
        // Only this task adds to `unplaced`, so it is the same after the wait.
        let seq = await durable.position()
        for id in unplaced { places[id] = seq }
        unplaced = []
        if atRest { rest = RestPoint(seq: seq, emitted: mark) }
        if liveGaps.contains(where: { $0.upperBound <= seq }) {
            liveGaps.removeAll { $0.upperBound <= seq }
            skipped()
        }
        if journalIsFull { await relieve(at: seq) }
    }

    /// Cuts the journal at the last place the session was at rest. For the host, once it
    /// has stored what it took from `events`: it is refused (false) while the consumer has
    /// not taken every event up to that place, because a crash would then lose them for
    /// good. False also when there is nothing new to cut, when the session does not run,
    /// while a refusal is owed or a written message is not named yet, and without a broker.
    public func checkpoint() async -> Bool {
        guard let durable, phase == .running, owed.isEmpty, unacked.isEmpty, let rest, rest.seq > cutThrough,
              emitted - queue.count >= rest.emitted
        else { return false }
        cutThrough = rest.seq
        await durable.checkpoint(through: rest.seq)
        return true
    }

    /// What the broker says of its journal, told to the host as it is (`AgentNotice.paused`):
    /// a full disk pauses the session for the user. Nothing is told once it does not run.
    func tellPause(_ state: BrokerDegradation?) {
        guard phase == .running else { return }
        emit([.notice(.paused(SessionPause(state)))])
    }

    /// What the broker says of its journal. "Full" is a state, not an event: it holds until
    /// the broker says otherwise (a recovery, or the nil a welcome begins with), and while
    /// it holds the journal is cut at once and again after every handled line.
    func degraded(_ full: Bool) async {
        journalIsFull = full
        if full { await relieve(at: nil) }
    }

    /// The broker's journal is full, and it reads the process no more until it is cut.
    /// 1. The last place of rest, when that is new: nothing a restore needs is before it.
    /// 2. Then behind the reader, in the middle of a turn: at the line the reading task
    ///    just handled (`seq`), or for any other caller one before the transport's position.
    ///    Never at or past a request that still needs its answer: an open one, or one that
    ///    is owed a refusal. Cut there, a restore could not show or refuse it.
    ///
    /// It runs when the broker says "full", after every handled line while that holds, and
    /// after a request got its answer (an answer, a written refusal; a withdrawal is a
    /// line), so a process the full journal paused is not left paused behind a request
    /// that has since closed.
    /// A restore from a journal cut inside a turn does not show all of that turn: the first
    /// such cut tells the user (`journal-cut`). A cut at a place of rest tells nothing.
    func relieve(at seq: Int64?) async {
        guard let durable, phase == .running, journalIsFull else { return }
        if let rest, rest.seq > cutThrough {
            cutThrough = rest.seq
            await durable.checkpoint(through: rest.seq)
        }
        // The reading task knows the line it handled (`seq`). Anybody else only knows what
        // the reader has taken: its last line may still be in hand, a request among them
        // whose place is not noted yet, so the cut stays one before it.
        let limit: Int64
        if let seq {
            limit = seq
        } else {
            limit = await durable.position() - 1
        }
        // Places of requests that got their answer meanwhile no longer hold the cut.
        places = places.filter { open[$0.key] != nil || pendingRefusals.contains($0.key) }
        let target = min(limit, (places.values.min() ?? .max) - 1)
        guard target > cutThrough else { return }
        cutThrough = target
        if !toldCut {
            toldCut = true
            emit([.notice(.warning(Self.journalCutWarning))])
        }
        await durable.checkpoint(through: target)
    }
}

extension ClaudeSession: DurableSession {}

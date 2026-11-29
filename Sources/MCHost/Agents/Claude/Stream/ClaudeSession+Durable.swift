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
extension ClaudeSession {
    /// How often a write that timed out is tried, in all.
    static let durableWriteTries = 3
    /// An `AgentNotice.warning` code: the journal was full in the middle of a turn and was
    /// cut there, so a restore from it would not show all of that turn.
    static let journalCutWarning = "journal-cut"

    // MARK: Writes

    /// The id a write goes out under.
    /// - A message: the id the client gave it.
    /// - An answer: made from the id of the CLI's request, and from how often the CLI used
    ///   that id before, so the answer to a later request under it is another write.
    /// - A control request of Octopod's: made from its request id, which no restore reuses.
    func writeId(_ key: ClaudeOutbound.WriteKey) -> UUID {
        switch key {
        case .message(let id): id
        case .answer(let request): Self.derivedId("answer", request, reuses[request] ?? 0)
        case .request(let id): Self.derivedId("request", id, 0)
        }
    }

    /// A UUID (version 5 in form) from a SHA-256 of the parts: the same parts, the same id.
    static func derivedId(_ kind: String, _ id: String, _ use: Int) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("octopod:\(kind):\(use):\(id)".utf8)).prefix(16))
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

    /// The handshake is done: the journal keeps it for good, and the session listens for a
    /// journal that is full. `seq` is where a fold found the handshake to end; nil is "what
    /// was read so far", after a live handshake.
    func secure(through seq: Int64?) async {
        guard let durable, phase == .running else { return }
        if journalWatch == nil {
            journalWatch = Task { [weak self] in
                for await state in durable.degradation where state == .journalFull {
                    await self?.journalFull()
                }
            }
        }
        if let seq {
            await durable.pin(through: seq)
        } else {
            await durable.pin(through: await durable.position())
        }
    }

    /// After a line was handled and before the next is asked for: when the session is at
    /// rest, this is a place the journal may be cut at. The transport's position is then
    /// exactly the line that was handled.
    func markRest() async {
        guard let durable, mayCheckpoint else { return }
        let mark = emitted
        rest = RestPoint(seq: await durable.position(), emitted: mark)
    }

    /// Cuts the journal at the last place the session was at rest. For the host, once it
    /// has stored what it took from `events`: it is refused (false) while the consumer has
    /// not taken every event up to that place, because a crash would then lose them for
    /// good. False also when there is nothing new to cut, or no broker.
    public func checkpoint() async -> Bool {
        guard let durable, let rest, rest.seq > cutThrough, emitted - queue.count >= rest.emitted else { return false }
        cutThrough = rest.seq
        await durable.checkpoint(through: rest.seq)
        return true
    }

    /// The broker's journal is full, and it reads the process no more until it is cut. It
    /// is cut at once: at the last place of rest when that is new, else where the reader
    /// is, in the middle of a turn. A restore from a journal cut there would not show all of
    /// that turn, and the user is told (`journal-cut`).
    func journalFull() async {
        guard let durable, phase == .running else { return }
        if let rest, rest.seq > cutThrough {
            cutThrough = rest.seq
            return await durable.checkpoint(through: rest.seq)
        }
        let seq = await durable.position()
        cutThrough = max(cutThrough, seq)
        emit([.notice(.warning(Self.journalCutWarning))])
        await durable.checkpoint(through: seq)
    }
}

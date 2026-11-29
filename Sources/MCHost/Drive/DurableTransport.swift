import Foundation

/// A transport whose agent runs under a broker that outlives the host (`BrokerTransport`).
/// A driver that is given one can make its writes idempotent and say what the journal may
/// let go of.
public protocol DurableTransport: ReplayingTransport {
    /// Writes one line under the caller's id. The broker applies an id once, so a write
    /// that is repeated with its id (after a failure, a crash or a restart) is never doubled.
    func write(_ line: Data, id: UUID) async throws(TransportFailure)
    /// The number of the last record the stream's reader has taken; after an attach, of the
    /// last one in the replay.
    func position() async -> Int64
    /// Why the broker was never reached, or was lost. Nil while all is well. With any
    /// failure but `.gone`, what the agent does is not known: the host scans, and never
    /// starts a second agent for the session on its own. With `.gone`, a crash exit means
    /// "the broker recorded no exit", not "the agent was seen to end": the host scans and
    /// reaps the agent by identity before it starts anything for that session.
    func failure() async -> BrokerFailure?
    /// Keeps everything up to `seq` for good (the handshake). A pin asked beyond
    /// `position()` is cut down to it, so call it again once the reader has taken the rest.
    func pin(through seq: Int64) async
    /// Nothing at or before `seq` is needed to restore the session. Cut down to `position()`.
    func checkpoint(through seq: Int64) async
    /// The numbers that are missing: a replay's gaps, then every gap the live stream skips.
    /// Lines in a gap were written by the agent and are not in the stream.
    var gaps: AsyncStream<ClosedRange<Int64>> { get }
    /// The broker's reason while it cannot journal and does not read the agent; nil once it
    /// can again, and after every reconnect until it says otherwise.
    var degradation: AsyncStream<BrokerDegradation?> { get }
    /// Lets go of the agent without ending it: the broker and the agent run on, the stream
    /// ends without `exited`, and waiting writes fail with `notRunning`.
    func detach() async
}

import Darwin
import Foundation

/// An agent that runs under its session's broker (`octopod-agentd`), as an `AgentTransport`.
///
/// The broker owns the agent's process and the journal, and outlives the app. This class is
/// the host's end of the broker's socket.
///
/// - **`start()`** returns at once. In the background it launches the broker (`.launch`) or
///   finds the one that runs (`.attach`), says `hello`, and reads the replay. `replay()`,
///   `identity()`, `write`, `stop` and `failure()` wait until that is decided.
/// - **Launch:** `replay()` is nil and every line of the agent is a live event.
///   **Attach:** `replay()` holds everything the journal kept, and the stream continues
///   after it. No record is given twice: one whose number was already seen is skipped.
/// - **The stream is pulled.** A line counts as taken when the reader asked for it;
///   `position()` is the number of the last one taken. At most `Limits.maxQueuedLines`
///   lines or `maxQueuedBytes` bytes wait for the reader; then the socket is not read, and
///   the broker stops reading the agent.
/// - **A lost connection is not the agent's end.** The transport connects again and names
///   the last number it has. `busy` and a close without an answer are tried again, after
///   each wait of `Limits.backoff`; when those are used up the broker is given up, and the
///   stream ends with a crash. When nobody listens any more, the journal on disk is read:
///   its remaining lines are delivered, and its exit, or a crash when it has none.
/// - **A line the broker could not keep** (`dropped`) is reported as `oversizedLine`, as
///   `SubprocessTransport` reports it, so a driver fails what waited for that line.
/// - **`detach()`** closes the socket and ends the stream without an `exited`: the agent
///   has not exited. It runs on under its broker.
///
/// Everything read from the socket and from the journal is untrusted: bounded, strictly
/// decoded, and never run.
public final class BrokerTransport: ReplayingTransport {
    public enum Mode: Sendable, Equatable {
        /// Start a broker for these arguments. The session's folder must hold no journal.
        case launch(BrokerArguments)
        /// Attach to the broker that already runs this session.
        case attach(sessionId: String)
    }

    public struct Limits: Sendable, Equatable {
        /// The longest line written to the agent.
        public var maxLineBytes = 8 << 20
        /// Lines that may wait for the reader before the socket is no longer read.
        public var maxQueuedLines = 1_024
        public var maxQueuedBytes = 32 << 20
        /// Writes that may wait for their answer, and their bytes.
        public var maxPendingWrites = 1_024
        public var maxPendingWriteBytes = 32 << 20
        /// The most a replay may hold: more than any journal keeps.
        public var maxReplayBytes = 96 << 20
        public var maxReplayItems = 1 << 21
        /// How long a broker has to answer a hello.
        public var helloTimeout: Duration = .seconds(10)
        /// How long a replay may take after the welcome.
        public var replayTimeout: Duration = .seconds(60)
        /// How long a write waits for `written`. The agent may still get the line later:
        /// repeat it with the same id.
        public var writeTimeout: Duration = .seconds(60)
        /// How long a stop waits for the exit beyond its grace.
        public var stopMargin: Duration = .seconds(10)
        /// The waits before each further try to connect. After the last, the broker is given up.
        public var backoff: [Duration] = [50, 100, 200, 400, 800, 1_600].map(Duration.milliseconds)
        /// A connection that lasted this long was of use: the next loss is tried from the start.
        public var stableAfter: Duration = .seconds(5)

        public init() {}
    }

    /// Tells the attachment when the stream that reads it is gone. The stream's closure
    /// holds the only reference, so this runs when the stream is dropped, read or not.
    private final class StreamOwner: Sendable {
        let attachment: BrokerAttachment

        init(_ attachment: BrokerAttachment) {
            self.attachment = attachment
        }

        deinit {
            let attachment = attachment
            Task { await attachment.abandon() }
        }
    }

    /// The broker's state: its reason while it cannot journal and does not read the agent,
    /// nil once it has recovered. Only the newest is kept.
    public let degradation: AsyncStream<BrokerDegradation?>

    private let attachment: BrokerAttachment
    /// The session id names a folder and a socket under `paths`.
    private let isValid: Bool

    /// `journal` reads a session's folder when its broker is gone.
    public init(
        mode: Mode, paths: BrokerPaths, launcher: BrokerLauncher, connect: @escaping BrokerConnect = BrokerLink.connect, build: String,
        clock: BrokerClock = .live, limits: Limits = .init(),
        journal: @escaping @Sendable (URL) -> TransportReplay? = { JournalReader.read(directory: $0, limits: .init()) }
    ) {
        let sessionId: String
        switch mode {
        case .launch(let arguments): sessionId = arguments.sessionId
        case .attach(let id): sessionId = id
        }
        let socket = try? paths.socket(sessionId)
        let folder = try? paths.folder(sessionId)
        isValid = socket != nil && folder != nil
        let (stream, continuation) = AsyncStream<BrokerDegradation?>.makeStream(bufferingPolicy: .bufferingNewest(1))
        degradation = stream
        attachment = BrokerAttachment(
            mode: mode, sessionId: sessionId, socket: socket ?? paths.agents, folder: folder ?? paths.agents, launcher: launcher,
            connect: connect, build: BrokerLauncher.buildName(build), clock: clock, limits: limits, journal: journal,
            degradation: continuation)
    }

    // MARK: AgentTransport

    /// Starts to launch or attach, once. Throws `spawnFailed(EINVAL)` for a session id that
    /// is not a UUID or a data folder whose socket path is too long, and `spawnFailed(EBUSY)`
    /// for a second call. A broker that cannot be reached ends the stream with a crash;
    /// `failure()` says why.
    public func start() throws(TransportFailure) -> AsyncStream<TransportEvent> {
        guard isValid else { throw .spawnFailed(errno: EINVAL) }
        guard attachment.begin() else { throw .spawnFailed(errno: EBUSY) }
        let attachment = attachment
        let owner = StreamOwner(attachment)
        Task { await attachment.run() }
        return AsyncStream(unfolding: { await owner.attachment.next() }, onCancel: { Task { await attachment.abandon() } })
    }

    /// Writes one line to the agent, under a new id. See `write(_:id:)`.
    public func write(_ line: Data) async throws(TransportFailure) {
        try await write(line, id: UUID())
    }

    /// Writes one line to the agent and returns when the broker says the agent has taken it.
    ///
    /// The broker journals `id` and applies it once. So a caller that repeats a write with
    /// the same id (after a failure, a crash or a restart) never doubles it. A write that
    /// is waiting when the connection breaks is sent again with its id after the reconnect.
    ///
    /// Throws when the broker refused the line (`writeFailed` with `ENOSPC` for a full disk,
    /// `EDQUOT` for a full journal, `EPIPE` when the agent's input is closed, `EAGAIN` when
    /// the agent does not read; `notRunning` after the exit; `lineTooLong`), when no answer
    /// came in time (`ETIMEDOUT`), and with `notRunning` when the transport is not attached.
    /// After a refusal nothing reached the agent. After any other failure it is not known:
    /// repeat with the same id.
    public func write(_ line: Data, id: UUID) async throws(TransportFailure) {
        if let failure = await attachment.write(line, id: id) { throw failure }
    }

    public func closeInput() async {
        await attachment.closeInput()
    }

    /// Asks the broker to stop the agent and returns its exit. While a stop waits, lines are
    /// queued for the reader without a bound, so the exit is read past lines nobody has
    /// taken. When the broker does not answer within `grace` and `Limits.stopMargin`, the
    /// connection is given up and the exit is a crash: the agent may still run, and the next
    /// scan finds it.
    public func stop(grace: Duration) async -> AgentExit {
        await attachment.stop(grace: grace)
    }

    /// The agent's process, as the broker named it. Nil before `start`, after the exit and
    /// after `detach`.
    public func identity() async -> ProcessIdentity? {
        await attachment.identity()
    }

    // MARK: ReplayingTransport

    public func replay() async -> TransportReplay? {
        await attachment.replay()
    }

    // MARK: The broker

    /// Why the broker was never reached, or was lost. Nil while all is well.
    public func failure() async -> BrokerFailure? {
        await attachment.currentFailure()
    }

    /// The number of the last record the stream's reader has taken; after an attach, of the
    /// last one in the replay. The host's own writes have numbers too, so this grows in steps.
    public func position() async -> Int64 {
        await attachment.position()
    }

    /// Tells the broker that nothing at or before `seq` is needed to restore the session.
    /// A number beyond `position()` is cut down to it: nothing the reader has not taken is
    /// ever given up.
    public func checkpoint(through seq: Int64) async {
        await attachment.checkpoint(through: seq)
    }

    /// Tells the broker to keep everything up to `position()`: the handshake. Call it once
    /// the handshake is through. It does nothing on a transport that attached: that
    /// session's handshake was pinned by the host that launched it.
    public func pinHandshake() async {
        await attachment.pinHandshake()
    }

    /// Closes the socket. The broker and the agent run on; the stream ends without `exited`.
    public func detach() async {
        await attachment.detach()
    }
}

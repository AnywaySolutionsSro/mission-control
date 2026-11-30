import Foundation
import MCProtocol

public enum ConnectionError: Error, Equatable, Sendable {
    case notConnected
    /// Too much is queued for a link that is not taking it (`SendQueue`).
    case backpressure
}

/// The client's link to one host: (re)connects with backoff and says `.hello(cursor:)` with
/// the last event seq it saw. The host answers every hello with a snapshot of its whole
/// state (it does not replay from the cursor), which resets the seq here; an event at or
/// below the last seq is a duplicate and is dropped. Retries forever until `stop()`.
///
/// A link counts as `.connected` only once the host has sent a valid line after hello.
/// Over ssh, writing hello succeeds as soon as ssh starts, before it has reached or
/// authenticated to the host; a channel that delivers nothing within
/// `Heartbeat.helloTimeout` is closed as dead.
///
/// Nothing here waits for the link. `send` queues (`SendQueue`) and a task per channel
/// writes, so a full ssh pipe never holds up reading, the heartbeat or `checkNow()`.
///
/// With a host that announces `HostFeature.ping`, a heartbeat pings every
/// `Heartbeat.interval`. Anything from the host proves the link, also bytes of a line still
/// arriving; after `Heartbeat.silenceLimit` of silence it is declared dead. With a host that
/// also announces `HostFeature.linkAck` the limits are the fast ones (`Heartbeat.default`),
/// each ping acknowledges the bytes received (`LinkAck`), and one more goes out whenever
/// `LinkAck.ackEveryBytes` arrived. An older host keeps `Heartbeat.legacy`.
/// `checkNow()` probes at once (after wake or a network change). A dead link is closed,
/// `resetTransport` runs (dropping a hung ssh master) and the next attempt starts without
/// waiting for the backoff.
public actor HostConnection {
    public typealias ChannelFactory = @Sendable () async throws -> any ByteChannel
    public typealias Sleep = @Sendable (Duration) async throws -> Void
    public typealias Now = @Sendable () -> ContinuousClock.Instant

    public nonisolated let messages: AsyncStream<ServerMessage>
    public nonisolated let states: AsyncStream<ConnectionState>
    /// The round-trip time of each answered ping, and nil whenever a live link ends.
    public nonisolated let latencies: AsyncStream<Duration?>
    /// What each live link's host announced in its snapshot (`HostFeature`), and an empty
    /// set whenever a live link ends.
    public nonisolated let features: AsyncStream<Set<HostFeature>>
    /// The seq of the newest event delivered on `messages`.
    public private(set) var lastSeq: Int64?
    /// The most recent non-nil `ByteChannel.diagnostics()` of a channel that ended
    /// (sanitized, for example the tail of ssh's stderr).
    public private(set) var lastChannelError: String?

    /// How many state changes `states` keeps for a slow reader (only the newest matter).
    public static let stateBufferSize = 16
    /// How many bytes may wait to be written: room for a few of the largest lines (an
    /// attachment chunk is about 700 KB).
    public static let defaultSendLimitBytes = 4 * 1024 * 1024
    /// Shown, as `.failed`, when the host speaks a newer protocol than this client.
    public static let updateMessage = "Update Octopod on this Mac"

    private let messageSink: AsyncStream<ServerMessage>.Continuation
    private let stateSink: AsyncStream<ConnectionState>.Continuation
    let latencySink: AsyncStream<Duration?>.Continuation
    private let featureSink: AsyncStream<Set<HostFeature>>.Continuation
    private let makeChannel: ChannelFactory
    private let backoff: Backoff
    private let sleepFor: Sleep
    /// The limits with a host that announces `HostFeature.linkAck`, and with an older one.
    let heartbeat: Heartbeat
    let legacyHeartbeat: Heartbeat
    /// The limits in use on the current link (set by its snapshot).
    var timing: Heartbeat
    /// Waits between heartbeats and for a probe's answer (tests advance it by hand).
    let tick: Sleep
    let now: Now
    private let resetTransport: @Sendable () async -> Void
    /// The channel being opened or used, closed by `stop()`.
    private(set) var currentChannel: (any ByteChannel)?
    /// The channel once the host has spoken; `send` requires it.
    private(set) var liveChannel: (any ByteChannel)?
    private var runTask: Task<Void, Never>?
    private var stopped = false
    /// The host speaks a newer protocol: retrying cannot help.
    private var incompatible = false
    /// The backoff wait in progress, which `checkNow()` cuts short.
    private var backoffWait: Task<Void, any Error>?
    /// The next attempt starts at once, on a fresh transport.
    private var skipBackoff = false
    /// The current channel was closed because it is (or may be) dead.
    private var linkDead = false
    /// The last message of the link that just ended was the host's `error`: its last word
    /// before it closed the connection.
    private var endedOnError = false
    /// Counts connections, so a heartbeat of an ended one never acts on the next.
    private(set) var generation = 0
    var pinger = Pinger()
    var heartbeatTask: Task<Void, Never>?
    /// Waits to acknowledge bytes that did not make a step (`scheduleQuietAck`).
    var quietAckTask: Task<Void, Never>?
    var probeTask: Task<Void, Never>?
    var helloTask: Task<Void, Never>?
    /// What is yet to be written to the current channel, and the task that writes it.
    var outbound: SendQueue
    var writerTask: Task<Void, Never>?
    /// The writer waiting for something to write.
    var writerIdle: CheckedContinuation<Void, Never>?
    let sendLimitBytes: Int

    public init(
        makeChannel: @escaping ChannelFactory,
        backoff: Backoff = .default,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        heartbeat: Heartbeat = .default,
        legacyHeartbeat: Heartbeat = .legacy,
        tick: @escaping Sleep = { try await Task.sleep(for: $0) },
        now: @escaping Now = { ContinuousClock.now },
        sendLimitBytes: Int = HostConnection.defaultSendLimitBytes,
        resetTransport: @escaping @Sendable () async -> Void = {}
    ) {
        (messages, messageSink) = AsyncStream.makeStream()
        (states, stateSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(Self.stateBufferSize))
        (latencies, latencySink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        (features, featureSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.makeChannel = makeChannel
        self.backoff = backoff
        self.sleepFor = sleep
        self.heartbeat = heartbeat
        self.legacyHeartbeat = legacyHeartbeat
        timing = heartbeat
        self.tick = tick
        self.now = now
        self.sendLimitBytes = sendLimitBytes
        outbound = SendQueue(limitBytes: sendLimitBytes)
        self.resetTransport = resetTransport
    }

    /// Starts connecting. Does nothing if already started or stopped.
    public func start() {
        guard runTask == nil, !stopped else { return }
        stateSink.yield(.connecting)
        runTask = Task { await self.run() }
    }

    /// Ends the connection and all retries, then finishes `messages` and `states`.
    public func stop() async {
        stopped = true
        runTask?.cancel()
        await currentChannel?.close()
        await runTask?.value
        messageSink.finish()
        stateSink.finish()
        latencySink.finish()
        featureSink.finish()
    }

    /// Asks for fresh proof that the link works, for when it may have died unnoticed (wake
    /// from sleep, a network change, the app returning after a long time). A live link is
    /// probed with a ping, or reopened when the host cannot answer pings. Otherwise the
    /// backoff wait or the attempt in progress is cut short and a new attempt starts at
    /// once on a fresh transport.
    public func checkNow() async {
        guard !stopped, runTask != nil else { return }
        if let channel = liveChannel, pinger.isEnabled {
            probe(on: channel)
            return
        }
        skipBackoff = true
        backoffWait?.cancel()
        await closeDeadChannel()
    }

    /// Closes the current channel as dead: the next attempt skips the backoff.
    func closeDeadChannel() async {
        guard let channel = currentChannel else { return }
        linkDead = true
        await channel.close()
    }

    private func run() async {
        var attempt = 0
        while !stopped {
            // A link the host ended with an error is a failed attempt too: reconnecting at
            // once would only be refused again, so the backoff keeps growing.
            if await connectOnce(), !endedOnError { attempt = 0 }
            if stopped { return }
            if incompatible {
                stateSink.yield(.failed(Self.updateMessage))
                return
            }
            attempt += 1
            stateSink.yield(.reconnecting(attempt: attempt))
            if !skipBackoff {
                await waitBackoff(backoff.delay(forAttempt: attempt))
                if stopped { return }
            }
            if skipBackoff {
                skipBackoff = false
                attempt = 0
                await resetTransport()
            }
        }
    }

    /// Sleeps for `delay` unless `checkNow()` cuts it short or the run is cancelled.
    private func waitBackoff(_ delay: Duration) async {
        let sleep = sleepFor
        let wait = Task { try await sleep(delay) }
        backoffWait = wait
        await withTaskCancellationHandler {
            _ = await wait.result
        } onCancel: {
            wait.cancel()
        }
        backoffWait = nil
    }

    /// Runs one connection until it ends. Returns whether the host spoke (`.connected`).
    /// Any failure (opening, hello, I/O, an undecodable line) ends this connection and
    /// leads to a retry, so a bad line can never be acted on.
    private func connectOnce() async -> Bool {
        let channel: any ByteChannel
        do {
            channel = try await makeChannel()
        } catch {
            return false
        }
        currentChannel = channel
        generation += 1
        pinger = Pinger()
        endedOnError = false
        outbound = SendQueue(limitBytes: sendLimitBytes)
        var connected = false
        do {
            // stop() may have run while the channel was opening and could not close it.
            guard !stopped else { throw CancellationError() }
            let lines = channel.lines()
            try enqueue(.hello(cursor: lastSeq, protocolVersion: ProtocolVersion.current, features: ClientFeature.announced))
            startWriter(on: channel)
            startHelloDeadline(on: channel)
            var assembler = LineAssembler()
            for try await received in lines {
                if pinger.heard(lineBytes: received.count, at: now()), pinger.isEnabled {
                    sendPing(on: channel)
                } else {
                    scheduleQuietAck(on: channel)
                }
                var line = received
                var decoded = try decode(line)
                // A long line comes in pieces (`LineParts`): it is read once it is whole. A
                // broken piece throws, and the connection starts over.
                if case .linePart(let id, let index, let last, let text) = decoded {
                    guard let whole = try assembler.take(id: id, index: index, last: last, text: text) else { continue }
                    line = whole
                    decoded = try decode(line)
                }
                // A newer host's message that this client does not know is skipped.
                guard let message = decoded else { continue }
                if case .event(_, .snapshot(_, _, _, let version)) = message, version > ProtocolVersion.current {
                    incompatible = true
                    break
                }
                if !connected {
                    connected = true
                    liveChannel = channel
                    helloTask?.cancel()
                    helloTask = nil
                    stateSink.yield(.connected)
                }
                if case .pong(let nonce) = message {
                    // A host that still answers pings did not end this link with its error.
                    endedOnError = false
                    receivedPong(nonce)
                    continue
                }
                switch message {
                case .error, .failure: endedOnError = true
                default: endedOnError = false
                }
                deliver(message)
                if case .event(_, .snapshot) = message {
                    let announced = HostFeature.announced(in: line)
                    featureSink.yield(announced ?? [])
                    startHeartbeat(features: announced, on: channel)
                }
            }
        } catch {
            // The connection is over either way; the caller reconnects with backoff.
        }
        stopHeartbeat()
        stopWriter()
        if connected {
            latencySink.yield(nil)
            featureSink.yield([])
        }
        if linkDead {
            linkDead = false
            skipBackoff = true
        }
        liveChannel = nil
        currentChannel = nil
        await channel.close()
        if let diagnostics = await channel.diagnostics() {
            lastChannelError = diagnostics
        }
        return connected
    }

    /// One line from the host; nil for a newer host's message this client does not know.
    private func decode(_ line: Data) throws -> ServerMessage? {
        do {
            return try LineCodec.decodeKnown(ServerMessage.self, from: line)
        } catch {
            // A newer host's snapshot may not decode; its version still can.
            incompatible = Self.announcedVersion(in: line).map { $0 > ProtocolVersion.current } ?? false
            throw error
        }
    }

    /// The `protocolVersion` of a snapshot line, read without decoding anything else.
    static func announcedVersion(in line: Data) -> Int? {
        (try? JSONDecoder().decode(VersionProbe.self, from: line))?.version
    }

    /// `{"event":{"_1":{"snapshot":{"protocolVersion":N}}}}`, everything else ignored.
    private struct VersionProbe: Decodable {
        let version: Int

        private enum Key: String, CodingKey {
            case event, payload = "_1", snapshot, protocolVersion
        }

        init(from decoder: any Decoder) throws {
            let event = try decoder.container(keyedBy: Key.self).nestedContainer(keyedBy: Key.self, forKey: .event)
            let snapshot = try event.nestedContainer(keyedBy: Key.self, forKey: .payload)
                .nestedContainer(keyedBy: Key.self, forKey: .snapshot)
            version = try snapshot.decode(Int.self, forKey: .protocolVersion)
        }
    }

    /// A snapshot is the host's full state, so it is always delivered and resets the seq
    /// (a restarted host may start over below it). Usage is host state too and always
    /// delivered. Other events at or below `lastSeq` are replays already delivered.
    private func deliver(_ message: ServerMessage) {
        if case .event(let seq, let event) = message {
            switch event {
            case .snapshot:
                lastSeq = seq
            case .usage:
                // Host state, like a snapshot: a new subscription gets it at the snapshot's seq.
                lastSeq = max(lastSeq ?? seq, seq)
            default:
                if let lastSeq, seq <= lastSeq { return }
                lastSeq = seq
            }
        }
        messageSink.yield(message)
    }
}

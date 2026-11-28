import Foundation
import MCProtocol

public enum ConnectionError: Error, Equatable, Sendable {
    case notConnected
}

/// The client's link to one host: (re)connects with backoff, says `.hello(cursor:)` with
/// the last event seq it saw so the host replays what was missed, and drops replayed
/// duplicates. Retries forever until `stop()`.
///
/// A link counts as `.connected` only once the host has sent a valid line after hello
/// (the host always answers hello with a snapshot). Over ssh, writing hello succeeds as
/// soon as ssh starts, before it has reached or authenticated to the host.
public actor HostConnection {
    public typealias ChannelFactory = @Sendable () async throws -> any ByteChannel
    public typealias Sleep = @Sendable (Duration) async throws -> Void

    public nonisolated let messages: AsyncStream<ServerMessage>
    public nonisolated let states: AsyncStream<ConnectionState>
    /// The seq of the newest event delivered on `messages`.
    public private(set) var lastSeq: Int64?
    /// The most recent non-nil `ByteChannel.diagnostics()` of a channel that ended
    /// (sanitized, for example the tail of ssh's stderr).
    public private(set) var lastChannelError: String?

    /// How many state changes `states` keeps for a slow reader (only the newest matter).
    public static let stateBufferSize = 16
    /// Shown, as `.failed`, when the host speaks a newer protocol than this client.
    public static let updateMessage = "Update AI Mission Control on this Mac"

    private let messageSink: AsyncStream<ServerMessage>.Continuation
    private let stateSink: AsyncStream<ConnectionState>.Continuation
    private let makeChannel: ChannelFactory
    private let backoff: Backoff
    private let sleepFor: Sleep
    /// The channel being opened or used, closed by `stop()`.
    private var currentChannel: (any ByteChannel)?
    /// The channel once the host has spoken; `send` requires it.
    private var liveChannel: (any ByteChannel)?
    private var runTask: Task<Void, Never>?
    private var stopped = false
    /// The host speaks a newer protocol: retrying cannot help.
    private var incompatible = false

    public init(
        makeChannel: @escaping ChannelFactory,
        backoff: Backoff = .default,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
    ) {
        (messages, messageSink) = AsyncStream.makeStream()
        (states, stateSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(Self.stateBufferSize))
        self.makeChannel = makeChannel
        self.backoff = backoff
        self.sleepFor = sleep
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
    }

    /// Sends `message` on the current connection. Throws `.notConnected` unless the state
    /// is `.connected`. Success means written to the link, not processed by the host.
    public func send(_ message: ClientMessage) async throws {
        guard let channel = liveChannel else { throw ConnectionError.notConnected }
        try await channel.write(LineCodec.encode(message))
    }

    private func run() async {
        var attempt = 0
        while !stopped {
            if await connectOnce() { attempt = 0 }
            if stopped { return }
            if incompatible {
                stateSink.yield(.failed(Self.updateMessage))
                return
            }
            attempt += 1
            stateSink.yield(.reconnecting(attempt: attempt))
            do {
                try await sleepFor(backoff.delay(forAttempt: attempt))
            } catch {
                return
            }
        }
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
        var connected = false
        do {
            // stop() may have run while the channel was opening and could not close it.
            guard !stopped else { throw CancellationError() }
            let lines = channel.lines()
            try await channel.write(LineCodec.encode(ClientMessage.hello(cursor: lastSeq, protocolVersion: ProtocolVersion.current)))
            for try await line in lines {
                let message: ServerMessage
                do {
                    message = try LineCodec.decode(ServerMessage.self, from: line)
                } catch {
                    // A newer host's snapshot may not decode; its version still can.
                    incompatible = Self.announcedVersion(in: line).map { $0 > ProtocolVersion.current } ?? false
                    throw error
                }
                if case .event(_, .snapshot(_, _, _, let version)) = message, version > ProtocolVersion.current {
                    incompatible = true
                    break
                }
                if !connected {
                    connected = true
                    liveChannel = channel
                    stateSink.yield(.connected)
                }
                deliver(message)
            }
        } catch {
            // The connection is over either way; the caller reconnects with backoff.
        }
        liveChannel = nil
        currentChannel = nil
        await channel.close()
        if let diagnostics = await channel.diagnostics() {
            lastChannelError = diagnostics
        }
        return connected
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

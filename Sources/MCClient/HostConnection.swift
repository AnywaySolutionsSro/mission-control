import Foundation
import MCProtocol

public enum ConnectionError: Error, Equatable, Sendable {
    case notConnected
}

/// The client's link to one host: (re)connects with backoff, says `.hello(cursor:)` with
/// the last event seq it saw so the host replays what was missed, and drops replayed
/// duplicates. Retries forever until `stop()`.
public actor HostConnection {
    public typealias ChannelFactory = @Sendable () async throws -> any ByteChannel
    public typealias Sleep = @Sendable (Duration) async throws -> Void

    public nonisolated let messages: AsyncStream<ServerMessage>
    public nonisolated let states: AsyncStream<ConnectionState>
    /// The seq of the newest event delivered on `messages`.
    public private(set) var lastSeq: Int64?

    private let messageSink: AsyncStream<ServerMessage>.Continuation
    private let stateSink: AsyncStream<ConnectionState>.Continuation
    private let makeChannel: ChannelFactory
    private let backoff: Backoff
    private let sleepFor: Sleep
    private var channel: (any ByteChannel)?
    private var runTask: Task<Void, Never>?
    private var stopped = false

    public init(
        makeChannel: @escaping ChannelFactory,
        backoff: Backoff = .default,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
    ) {
        (messages, messageSink) = AsyncStream.makeStream()
        (states, stateSink) = AsyncStream.makeStream()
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
        await channel?.close()
        await runTask?.value
        messageSink.finish()
        stateSink.finish()
    }

    /// Sends `message` on the current connection.
    public func send(_ message: ClientMessage) async throws {
        guard let channel else { throw ConnectionError.notConnected }
        try await channel.write(LineCodec.encode(message))
    }

    private func run() async {
        var attempt = 0
        while !stopped {
            if await connectOnce() { attempt = 0 }
            if stopped { return }
            attempt += 1
            stateSink.yield(.reconnecting(attempt: attempt))
            do {
                try await sleepFor(backoff.delay(forAttempt: attempt))
            } catch {
                return
            }
        }
    }

    /// Runs one connection until it ends. Returns whether it got as far as `.connected`.
    /// Any failure (opening, hello, I/O, an undecodable line) ends this connection and
    /// leads to a retry, so a bad line can never be acted on.
    private func connectOnce() async -> Bool {
        let channel: any ByteChannel
        do {
            channel = try await makeChannel()
        } catch {
            return false
        }
        var connected = false
        do {
            let lines = channel.lines()
            try await channel.write(LineCodec.encode(ClientMessage.hello(cursor: lastSeq)))
            guard !stopped else { throw CancellationError() }
            self.channel = channel
            connected = true
            stateSink.yield(.connected)
            for try await line in lines {
                try receive(line)
            }
        } catch {
            // The connection is over either way; the caller reconnects with backoff.
        }
        self.channel = nil
        await channel.close()
        return connected
    }

    private func receive(_ line: Data) throws {
        let message = try LineCodec.decode(ServerMessage.self, from: line)
        if case .event(let seq, _) = message {
            if let lastSeq, seq <= lastSeq { return }
            lastSeq = seq
        }
        messageSink.yield(message)
    }
}

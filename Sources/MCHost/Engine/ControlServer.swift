import Foundation
import MCProtocol
import MCSocket

/// The control socket the app connects to (directly on the Studio, through `ssh … nc -U`
/// from the laptop). Each line is a `ClientMessage`; `hello` starts the event stream, a
/// snapshot first. Replies to other messages go to the requesting connection only.
public final class ControlServer: Sendable {
    /// Decision details are cut to this many UTF-8 bytes ("…" included) when a line is too large.
    static let shrunkDetailBytes = 256 + "…".utf8.count
    /// The detail of every decision when even shortened details do not fit.
    static let droppedDetail = "(detail too large)"
    /// The answer to a well-formed message this host does not know.
    static let unsupportedMessage = "unsupported message"
    /// The answer to a relay hello from a process that is not `mc-relay`; the connection ends.
    static let relayRefused = "relay hello refused"

    private let server: UnixSocketServer

    /// `health` serves `watchHealth`; without it the host answers that health is not available.
    /// `ports` serves `watchPorts`; nil uses `engine.makePortWatcher()`. `relay` says which
    /// connections may announce a device (`RelayPeerCheck`): by default none.
    public init(
        engine: HostEngine, path: String, health: HealthMonitor? = nil, ports: PortWatcher? = nil,
        relay: RelayPeerCheck = .nobody
    ) throws {
        let watcher = ports ?? engine.makePortWatcher()
        server = try UnixSocketServer(path: path, idleTimeout: nil) { connection in
            await Self.serve(connection, engine: engine, health: health, ports: watcher, relay: relay)
        }
    }

    public func start() throws {
        try server.start()
    }

    public func stop() {
        server.stop()
    }

    /// Serves one connection; its timeline, supervisor, health and port watches end with it.
    static func serve(
        _ connection: LineConnection, engine: HostEngine, health: HealthMonitor? = nil, ports: PortWatcher? = nil,
        relay: RelayPeerCheck = .nobody
    ) async {
        // The one channel for what this client is sent later than a reply: timeline pushes
        // and supervisor updates. A client that falls behind it, or whose write fails, is
        // disconnected. Its id names this connection everywhere else too: port watches,
        // artifact downloads and rate limits.
        let outbox = ClientOutbox()
        let writer = Task {
            var messages = outbox.messages.makeAsyncIterator()
            while let message = await messages.next(), await send(message, on: connection) {}
            await connection.close()
        }
        let watch = HealthWatch(monitor: health, connection: connection)
        var subscription: Task<Void, Never>?
        // Only a connection's first line may say who is connecting: `mc-relay` writes it
        // before any byte from the client, so the client behind it cannot. And only
        // `mc-relay` itself may write it: any other local process claiming to be a device
        // (to hide a later intrusion, or to flood alerts) is cut off.
        var isFirstLine = true
        // True once `mc-relay` announced this connection: its client is on another Mac.
        var isRemote = false
        while let line = try? await connection.readLine() {
            defer { isFirstLine = false }
            let decoded: ClientMessage?
            do {
                decoded = try LineCodec.decodeKnown(ClientMessage.self, from: line)
            } catch {
                await send(.error("invalid message"), on: connection)
                break
            }
            guard let message = decoded else {
                // A newer client's message: say so and keep the link.
                await send(.error(unsupportedMessage), on: connection)
                continue
            }
            if case .relayHello(let address, let keyFingerprint, let presenceKey) = message, isFirstLine {
                guard relay.admits(connection) else {
                    await engine.refusedRelayHello()
                    await send(.error(relayRefused), on: connection)
                    break
                }
                await engine.noteClient(address: address, keyFingerprint: keyFingerprint)
                // A laptop: its sensitive requests need proofs from the key its line names
                // (a key that does not parse is no key: those requests are refused).
                outbox.setPresence(.remote(key: presenceKey.flatMap(PresenceKeyText.decode)))
                isRemote = true
                continue
            }
            if await watch.handle(message) { continue }
            if let ports, await ports.intercept(message, client: outbox.id, connection: connection) {
                continue
            }
            guard case .hello(let cursor, _) = message else {
                let replying = Task {
                    for reply in await engine.handle(message, client: outbox) {
                        await send(reply, on: connection)
                    }
                }
                // Packing a bundle can take minutes: it must not hold up this connection.
                if !message.answersInBackground { await replying.value }
                continue
            }
            guard subscription == nil else {
                await send(.error("already subscribed"), on: connection)
                continue
            }
            let stream = await engine.subscribe(from: cursor, remote: isRemote)
            subscription = Task {
                var messages = stream.makeAsyncIterator()
                while let message = await messages.next(), await send(message, on: connection) {}
                // The stream ended (the client fell behind) or a write failed: drop the
                // connection so the client reconnects and starts again from a snapshot.
                await connection.close()
            }
        }
        subscription?.cancel()
        watch.stop()
        outbox.finish()
        writer.cancel()
        await engine.clientGone(outbox.id)
        await ports?.drop(client: outbox.id)
        await engine.clientDisconnected(outbox.id)
    }

    /// The message as one line within `LineCodec.maxLineBytes`. A line that is too large is
    /// re-encoded with every decision detail shortened, then with details dropped, so a large
    /// snapshot never stops a client from connecting. `nil` only when even that is too large.
    static func encode(_ message: ServerMessage) -> Data? {
        let attempts: [@Sendable (String) -> String] = [
            { $0 },
            { Headline.truncate($0, maxBytes: shrunkDetailBytes) },
            { _ in droppedDetail },
        ]
        for transform in attempts {
            if let data = try? LineCodec.encode(message.mappingDetails(transform)) { return data }
        }
        return nil
    }

    /// False when the message cannot be encoded within the line cap or written.
    @discardableResult
    static func send(_ message: ServerMessage, on connection: LineConnection) async -> Bool {
        guard let data = encode(message) else { return false }
        do {
            try await connection.write(data)
            return true
        } catch {
            return false
        }
    }
}

extension ServerMessage {
    /// The same message with `transform` applied to every decision detail it carries.
    func mappingDetails(_ transform: (String) -> String) -> ServerMessage {
        guard case .event(let seq, let event) = self else { return self }
        func map(_ record: DecisionRecord) -> DecisionRecord { record.withDetail(transform(record.detail)) }
        switch event {
        case .snapshot(let sessions, let pending, let resolved, let version):
            return .event(seq: seq, .snapshot(
                sessions: sessions, pending: pending.map(map), resolved: resolved.map(map), protocolVersion: version))
        case .decisionCreated(let record):
            return .event(seq: seq, .decisionCreated(map(record)))
        case .decisionResolved(let record):
            return .event(seq: seq, .decisionResolved(map(record)))
        case .sessionUpdated, .sessionRemoved, .usage, .clientConnected, .unknown:
            return self
        }
    }
}

extension DecisionRecord {
    /// The record with `detail` replaced. A changed detail is marked truncated, so the card
    /// never offers Approve for a request the user cannot see in full.
    func withDetail(_ newDetail: String) -> DecisionRecord {
        DecisionRecord(
            id: id, sessionId: sessionId, requestId: requestId, toolName: toolName, headline: headline,
            detail: newDetail, status: status, decidedBy: decidedBy, reason: reason, createdAt: createdAt,
            decidedAt: decidedAt, ruleReason: ruleReason, detailTruncated: detailTruncated || newDetail != detail
        )
    }
}

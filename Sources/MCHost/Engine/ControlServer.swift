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

    private let server: UnixSocketServer

    /// `ports` serves `watchPorts`; nil uses `engine.makePortWatcher()`.
    public init(engine: HostEngine, path: String, ports: PortWatcher? = nil) throws {
        let watcher = ports ?? engine.makePortWatcher()
        server = try UnixSocketServer(path: path, idleTimeout: nil) { connection in
            await Self.serve(connection, engine: engine, ports: watcher)
        }
    }

    public func start() throws {
        try server.start()
    }

    public func stop() {
        server.stop()
    }

    /// Serves one connection; its port watches end with it.
    static func serve(_ connection: LineConnection, engine: HostEngine, ports: PortWatcher? = nil) async {
        let client = UUID()
        await serveLines(connection, engine: engine, ports: ports, client: client)
        await ports?.drop(client: client)
    }

    private static func serveLines(
        _ connection: LineConnection, engine: HostEngine, ports: PortWatcher?, client: UUID
    ) async {
        var subscription: Task<Void, Never>?
        defer { subscription?.cancel() }
        // Only a connection's first line may say who is connecting: `mc-relay` writes it
        // before any byte from the client, so the client behind it cannot.
        var isFirstLine = true
        while let line = try? await connection.readLine() {
            guard let message = try? LineCodec.decode(ClientMessage.self, from: line) else {
                await send(.error("invalid message"), on: connection)
                return
            }
            defer { isFirstLine = false }
            if case .relayHello(let address, let keyFingerprint) = message, isFirstLine {
                await engine.noteClient(address: address, keyFingerprint: keyFingerprint)
                continue
            }
            if let ports, await ports.intercept(message, client: client, connection: connection) {
                continue
            }
            guard case .hello(let cursor, _) = message else {
                for reply in await engine.handle(message) {
                    await send(reply, on: connection)
                }
                continue
            }
            guard subscription == nil else {
                await send(.error("already subscribed"), on: connection)
                continue
            }
            let stream = await engine.subscribe(from: cursor)
            subscription = Task {
                var messages = stream.makeAsyncIterator()
                while let message = await messages.next(), await send(message, on: connection) {}
                // The stream ended (the client fell behind) or a write failed: drop the
                // connection so the client reconnects and starts again from a snapshot.
                await connection.close()
            }
        }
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
        case .sessionUpdated, .sessionRemoved, .clientConnected, .unknown:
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

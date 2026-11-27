import Foundation
import MCProtocol
import MCSocket

/// The control socket the app connects to (directly on the Studio, through `ssh … nc -U`
/// from the laptop). Each line is a `ClientMessage`; `hello` starts the event stream, a
/// snapshot first. Replies to other messages go to the requesting connection only.
public final class ControlServer: Sendable {
    private let server: UnixSocketServer

    public init(engine: HostEngine, path: String) throws {
        server = try UnixSocketServer(path: path, idleTimeout: nil) { connection in
            await Self.serve(connection, engine: engine)
        }
    }

    public func start() throws {
        try server.start()
    }

    public func stop() {
        server.stop()
    }

    static func serve(_ connection: LineConnection, engine: HostEngine) async {
        var subscription: Task<Void, Never>?
        defer { subscription?.cancel() }
        while let line = try? await connection.readLine() {
            guard let message = try? LineCodec.decode(ClientMessage.self, from: line) else {
                await send(.error("invalid message"), on: connection)
                return
            }
            guard case .hello(let cursor) = message else {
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

    /// False when the message cannot be encoded within the line cap or written.
    @discardableResult
    static func send(_ message: ServerMessage, on connection: LineConnection) async -> Bool {
        guard let data = try? LineCodec.encode(message) else { return false }
        do {
            try await connection.write(data)
            return true
        } catch {
            return false
        }
    }
}

import Foundation
import MCProtocol
import MCSocket

/// The hook socket: one `HookEnvelope` line per connection from `mc-hook`.
///
/// Notification, stop and stopFailure are fire-and-forget and get no reply. A permission
/// request waits for its decision while also watching the connection: if the hook goes away
/// first (the user answered in the terminal, pressed Esc, or the session ended), the engine
/// detaches it and starts the grace period. Otherwise the `HookReply`, which names the
/// envelope's `requestId`, is written and the connection closed.
public final class HookIntake: Sendable {
    /// Each pending permission request holds one connection for as long as the user takes.
    public static let maxConnections = 256

    private let server: UnixSocketServer

    public init(engine: HostEngine, path: String) throws {
        server = try UnixSocketServer(path: path, idleTimeout: nil, maxConnections: Self.maxConnections) { connection in
            await Self.serve(connection, engine: engine)
        }
    }

    public func start() throws {
        try server.start()
    }

    public func stop() {
        server.stop()
    }

    private enum Outcome: Sendable {
        case reply(HookReply)
        case gone
    }

    static func serve(_ connection: LineConnection, engine: HostEngine) async {
        guard let line = try? await connection.readLine(),
              let envelope = try? LineCodec.decode(HookEnvelope.self, from: line)
        else { return }
        guard envelope.kind == .permissionRequest else {
            _ = await engine.handleHook(envelope)
            return
        }
        await withTaskGroup(of: Outcome.self) { group in
            group.addTask { .reply(await engine.handleHook(envelope)) }
            group.addTask {
                // mc-hook sends nothing more: end of stream (or anything else) means it is gone.
                _ = try? await connection.readLine()
                return .gone
            }
            if case .reply(let reply)? = await group.next(), let data = try? LineCodec.encode(reply) {
                try? await connection.write(data)
            }
            group.cancelAll()
            await connection.close()
        }
    }
}

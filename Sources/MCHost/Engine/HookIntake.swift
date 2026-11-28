import Foundation
import MCProtocol
import MCSocket

/// The hook socket: one `HookEnvelope` line per connection from `mc-hook`.
///
/// Every kind but a permission request is fire-and-forget and gets no reply. A permission
/// request waits for its decision while also watching the connection: if the hook goes away
/// first (the user answered in the terminal, pressed Esc, or the session ended), the engine
/// detaches it and starts the grace period. Otherwise the `HookReply`, which names the
/// envelope's `requestId`, is written and the connection closed.
public final class HookIntake: Sendable {
    /// Each pending permission request holds one connection for as long as the user takes.
    public static let maxConnections = 256

    /// `mc-hook` writes its envelope at once; a connection that sends nothing for this long
    /// is closed so it cannot hold a slot. After the first line there is no idle timeout.
    public static let defaultFirstLineTimeout: Duration = .seconds(5)

    private let server: UnixSocketServer

    public init(
        engine: HostEngine,
        path: String,
        firstLineTimeout: Duration = HookIntake.defaultFirstLineTimeout
    ) throws {
        server = try UnixSocketServer(path: path, idleTimeout: nil, maxConnections: Self.maxConnections) { connection in
            await Self.serve(connection, engine: engine, firstLineTimeout: firstLineTimeout)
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

    /// The first line, or `nil` (and the connection closed) at end of stream, on an error,
    /// or when nothing arrives within `timeout`.
    static func firstLine(of connection: LineConnection, timeout: Duration) async -> Data? {
        await withTaskGroup(of: Data?.self) { group in
            group.addTask { try? await connection.readLine() }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            // Two children, so `next()` always has a result; flatten its optional line.
            let first = await group.next().flatMap { $0 }
            group.cancelAll()
            if first == nil {
                // Wakes a read still blocked on a silent peer.
                await connection.close()
            }
            return first
        }
    }

    static func serve(_ connection: LineConnection, engine: HostEngine, firstLineTimeout: Duration) async {
        guard let line = await firstLine(of: connection, timeout: firstLineTimeout),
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

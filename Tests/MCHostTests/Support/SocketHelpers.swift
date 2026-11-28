import Foundation
import MCProtocol
import MCSocket
@testable import MCHost

struct ReadTimeout: Error {}

/// The next line decoded as `T`, `nil` at end of stream. On timeout the connection is
/// closed (which unblocks the read) and `ReadTimeout` is thrown.
func readMessage<T: Decodable & Sendable>(
    _ type: T.Type,
    from connection: LineConnection,
    timeout: Duration = .seconds(10)
) async throws -> T? {
    try await withThrowingTaskGroup(of: T?.self) { group in
        group.addTask {
            guard let line = try await connection.readLine() else { return nil }
            return try LineCodec.decode(T.self, from: line)
        }
        group.addTask {
            // Cancelled (the read finished first) means no timeout.
            try await Task.sleep(for: timeout)
            await connection.close()
            throw ReadTimeout()
        }
        defer { group.cancelAll() }
        return try await group.next() ?? nil
    }
}

/// Reads server messages until one matches, returning it (and failing on end of stream).
func readUntil(
    _ connection: LineConnection,
    timeout: Duration = .seconds(10),
    _ matches: (ServerMessage) -> Bool
) async throws -> ServerMessage {
    while true {
        guard let message = try await readMessage(ServerMessage.self, from: connection, timeout: timeout) else {
            throw ReadTimeout()
        }
        if matches(message) { return message }
    }
}

func send<T: Encodable>(_ value: T, on connection: LineConnection) async throws {
    try await connection.write(LineCodec.encode(value))
}

extension ServerMessage {
    var hostEvent: HostEvent? {
        if case .event(_, let event) = self { return event }
        return nil
    }
}

extension RelayPeerCheck {
    /// The test process plays `mc-relay`: its own executable is the one admitted, so the
    /// real check runs (peer pid, its executable, the same file) and passes for it alone.
    static var thisProcess: RelayPeerCheck {
        .executable(at: URL(fileURLWithPath: ProcessIdentity.executable(of: getpid()) ?? "/nonexistent"))
    }
}

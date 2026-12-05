import Foundation
import MCProtocol
import MCSocket
import Synchronization
@testable import MCHost

struct ReadTimeout: Error {}

/// The next line decoded as `T`, `nil` at end of stream. On timeout the connection is
/// closed (which unblocks the read) and `ReadTimeout` is thrown: `nil` always means the
/// peer ended the stream, never that this side gave up. The timeout only ends a read that
/// would hang, so it is generous; nothing waits for it when the peer answers.
func readMessage<T: Decodable & Sendable>(
    _ type: T.Type,
    from connection: LineConnection,
    timeout: Duration = .seconds(120)
) async throws -> T? {
    let timedOut = Mutex(false)
    return try await withThrowingTaskGroup(of: T?.self) { group in
        group.addTask {
            guard let line = try await connection.readLine() else { return nil }
            return try LineCodec.decode(T.self, from: line)
        }
        group.addTask {
            // Cancelled (the read finished first) means no timeout.
            try await Task.sleep(for: timeout)
            // Marked before the close: the read it unblocks may finish first.
            timedOut.withLock { $0 = true }
            await connection.close()
            throw ReadTimeout()
        }
        defer { group.cancelAll() }
        let message = try await group.next() ?? nil
        if timedOut.withLock({ $0 }) { throw ReadTimeout() }
        return message
    }
}

/// Reads server messages until one matches, returning it (and failing on end of stream).
func readUntil(
    _ connection: LineConnection,
    timeout: Duration = .seconds(120),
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

    /// The record of a `decisionState` reply (a decision handed back to the client that decided).
    var decisionState: DecisionRecord? {
        if case .decisionState(let record) = self { return record }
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

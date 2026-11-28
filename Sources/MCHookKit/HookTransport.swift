import Foundation
import MCProtocol
import MCSocket

/// Delivers hook envelopes to the host.
public protocol HookTransport: Sendable {
    /// Sends the envelope and waits for the host's reply (permission requests).
    func send(_ envelope: HookEnvelope) async throws -> HookReply
    /// Delivers the envelope without waiting for any reply (every kind but permission requests).
    func post(_ envelope: HookEnvelope) async throws
}

public enum HookTransportError: Error, Equatable, Sendable {
    /// The host closed the connection without a complete reply line.
    case noReply
    /// The host's verdict names a different request (or none).
    case mismatchedReply
}

/// Sends the envelope as one JSON line over the host's Unix socket. Writes give up after
/// `sendTimeout` without progress, so a stuck host cannot block the hook on the write.
public struct UnixSocketHookTransport: HookTransport {
    static let sendTimeout: Duration = .seconds(2)
    /// How long `post` waits for the host to close after the envelope was sent.
    public static let defaultCloseTimeout: Duration = .seconds(2)

    public let path: String
    let closeTimeout: Duration

    public init(path: String, closeTimeout: Duration = defaultCloseTimeout) {
        self.path = path
        self.closeTimeout = closeTimeout
    }

    public func send(_ envelope: HookEnvelope) async throws -> HookReply {
        try await withConnection { connection in
            try await connection.write(LineCodec.encode(envelope))
            guard let line = try await connection.readLine() else { throw HookTransportError.noReply }
            return try LineCodec.decode(HookReply.self, from: line)
        }
    }

    /// Writes the envelope, half-closes, then waits (at most `closeTimeout`) for the host to
    /// close: exiting before the host has read the line could lose it.
    public func post(_ envelope: HookEnvelope) async throws {
        let timeout = closeTimeout
        try await withConnection { connection in
            try await connection.write(LineCodec.encode(envelope))
            await connection.finishWriting()
            await withTaskGroup(of: Void.self) { group in
                group.addTask { _ = try? await connection.readLine() }
                group.addTask { try? await Task.sleep(for: timeout) }
                await group.next()
                // Wakes a read still waiting on a host that never closes.
                await connection.close()
                group.cancelAll()
            }
        }
    }

    /// Runs `body` on a fresh connection and always closes it.
    private func withConnection<T>(_ body: (LineConnection) async throws -> T) async throws -> T {
        let connection = try await UnixSocketClient.connect(path: path, sendTimeout: Self.sendTimeout)
        do {
            let result = try await body(connection)
            await connection.close()
            return result
        } catch {
            await connection.close()
            throw error
        }
    }
}

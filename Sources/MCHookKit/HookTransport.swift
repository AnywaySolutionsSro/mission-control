import Foundation
import MCProtocol
import MCSocket

/// Delivers hook envelopes to the host.
public protocol HookTransport: Sendable {
    /// Sends the envelope and waits for the host's reply (permission requests).
    func send(_ envelope: HookEnvelope) async throws -> HookReply
    /// Delivers the envelope without waiting for any reply (notification, stop, stopFailure).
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

    public let path: String

    public init(path: String) {
        self.path = path
    }

    public func send(_ envelope: HookEnvelope) async throws -> HookReply {
        try await withConnection { connection in
            try await connection.write(LineCodec.encode(envelope))
            guard let line = try await connection.readLine() else { throw HookTransportError.noReply }
            return try LineCodec.decode(HookReply.self, from: line)
        }
    }

    public func post(_ envelope: HookEnvelope) async throws {
        try await withConnection { connection in
            try await connection.write(LineCodec.encode(envelope))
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

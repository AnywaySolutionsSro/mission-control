import Foundation
import MCProtocol
import MCSocket

/// Delivers one hook envelope to the host and returns its reply.
public protocol HookTransport: Sendable {
    func send(_ envelope: HookEnvelope) async throws -> HookReply
}

public enum HookTransportError: Error, Equatable, Sendable {
    /// The host closed the connection without a reply line.
    case noReply
}

/// Sends the envelope as one JSON line over the host's Unix socket and reads one reply line.
public struct UnixSocketHookTransport: HookTransport {
    public let path: String

    public init(path: String) {
        self.path = path
    }

    public func send(_ envelope: HookEnvelope) async throws -> HookReply {
        let connection = try await UnixSocketClient.connect(path: path)
        do {
            let reply = try await exchange(envelope, over: connection)
            await connection.close()
            return reply
        } catch {
            await connection.close()
            throw error
        }
    }

    private func exchange(_ envelope: HookEnvelope, over connection: LineConnection) async throws -> HookReply {
        try await connection.write(LineCodec.encode(envelope))
        guard let line = try await connection.readLine() else { throw HookTransportError.noReply }
        return try LineCodec.decode(HookReply.self, from: line)
    }
}

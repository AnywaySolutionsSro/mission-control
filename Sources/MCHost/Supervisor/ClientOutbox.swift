import Foundation
import MCProtocol

/// One connected client's private channel: messages the host sends to that client alone,
/// later than the reply to its request (a supervisor run finishing, for example). The
/// control server writes everything yielded here to the client's connection.
public final class ClientOutbox: Sendable {
    /// Messages buffered for a slow client; it loses the newest beyond this, never blocks the host.
    public static let defaultBuffer = 256

    public let id = UUID()
    public let messages: AsyncStream<ServerMessage>
    private let continuation: AsyncStream<ServerMessage>.Continuation

    public init(buffer: Int = ClientOutbox.defaultBuffer) {
        (messages, continuation) = AsyncStream.makeStream(
            of: ServerMessage.self, bufferingPolicy: .bufferingOldest(buffer))
    }

    /// False once the client is gone (or too far behind): the sender then forgets it.
    @discardableResult
    public func send(_ message: ServerMessage) -> Bool {
        if case .enqueued = continuation.yield(message) { return true }
        return false
    }

    public func finish() {
        continuation.finish()
    }
}

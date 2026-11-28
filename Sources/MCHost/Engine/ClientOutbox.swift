import Foundation
import Synchronization
import MCProtocol

/// One connected client's private channel: everything the host sends to that client alone,
/// later than the reply to its request. Timeline pushes and supervisor updates both go
/// through it. The control server writes what is yielded here to the client's connection,
/// in order, from one task, so a slow client never holds up the service that sends.
///
/// The buffer is bounded. A client that falls more than `buffer` messages behind is cut
/// off (`send` ends the stream and returns false, and the control server then closes the
/// connection), so it reconnects and starts again from a snapshot instead of silently
/// missing a message.
public final class ClientOutbox: Sendable {
    public static let defaultBuffer = 256

    public let id: UUID
    public let messages: AsyncStream<ServerMessage>
    private let continuation: AsyncStream<ServerMessage>.Continuation
    private let connection = Mutex(ConnectionPresence.local)

    /// Who is on the other end: local until `mc-relay` announced a laptop (`ControlServer`).
    public var presence: ConnectionPresence { connection.withLock { $0 } }

    func setPresence(_ presence: ConnectionPresence) {
        connection.withLock { $0 = presence }
    }

    public init(id: UUID = UUID(), buffer: Int = ClientOutbox.defaultBuffer) {
        self.id = id
        (messages, continuation) = AsyncStream.makeStream(
            of: ServerMessage.self, bufferingPolicy: .bufferingOldest(buffer))
    }

    /// False once the client is gone or too far behind: the sender then forgets it.
    @discardableResult
    public func send(_ message: ServerMessage) -> Bool {
        if case .enqueued = continuation.yield(message) { return true }
        continuation.finish()
        return false
    }

    public func finish() {
        continuation.finish()
    }

    /// This client as the timeline service sees it.
    public var timelineClient: TimelineClient {
        TimelineClient(id: id) { [self] in send($0) }
    }
}

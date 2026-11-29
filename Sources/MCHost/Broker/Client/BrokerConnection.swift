import Darwin
import Foundation
import Synchronization

/// Why a broker's socket could not be connected to.
public enum BrokerConnectFailure: Error, Equatable, Sendable {
    /// Nobody listens: the socket file is not there, or nothing accepts on it
    /// (`ENOENT`, `ECONNREFUSED`). The same test a broker uses before it replaces a socket.
    case gone
    /// Something listens that must not be talked to: it runs as another user, or the path
    /// cannot be a broker's socket.
    case rejected
    /// Any other failure, with its `errno`. Whether a broker is there is not known.
    case failed(errno: Int32)
}

/// Why a `BrokerTransport` never reached its broker, or lost it.
///
/// Only `.gone` is an end of the session: the stream then ends with `exited`, from the
/// journal. With every other failure the stream ends without one, because the agent may
/// well run. The host then scans (`BrokerScanner`) and never starts another agent for the
/// session by itself.
public enum BrokerFailure: Error, Equatable, Sendable {
    /// The broker could not be started. `.status(73)` is a folder that already holds a
    /// journal or cannot be used; `.status(75)` is another broker on the session.
    case launch(BrokerLaunchFailure)
    /// Nobody listens on the session's socket and nothing holds its folder: the broker is
    /// gone. The stream ends with the journal's exit. When the journal has none, that exit
    /// is a crash, which means "the broker recorded no exit", not "the agent was seen to
    /// end": the host scans and reaps the agent by identity (`BrokerScan.dead`'s
    /// `agentAlive`) before it starts anything for that session.
    case gone
    /// Nobody listens on the socket, and a process still holds the session's folder: a
    /// broker that lost its socket, or one that is starting or ending.
    case notListening
    /// Another host is attached, and still was after `Limits.busyTimeout`.
    case busy
    /// The broker speaks none of this build's protocol versions; these are its own.
    case unsupported(protocols: [Int])
    /// What answered cannot be trusted: another user's process, another session, another
    /// journal, or more replay than a journal can hold.
    case invalid
    /// Something accepts connections and never answered a hello, on every retry.
    case unreachable
    /// A stop got no exit within its grace and `Limits.stopMargin`.
    case stopTimedOut
}

/// One connection between a host and a broker, as messages. Everything read from it is as
/// untrusted as the agent's own output.
public struct BrokerLink: Sendable {
    /// Queues one message. It never waits.
    public let send: @Sendable (HostToBroker) -> Void
    /// The next message. Nil when the connection has ended, and for a line that is too
    /// long or does not decode: the connection is then closed. One reader at a time.
    public let next: @Sendable () async -> BrokerToHost?
    /// Closes the connection. A pending `next` returns nil. The broker and its agent run on.
    public let close: @Sendable () -> Void

    public init(
        send: @escaping @Sendable (HostToBroker) -> Void, next: @escaping @Sendable () async -> BrokerToHost?,
        close: @escaping @Sendable () -> Void
    ) {
        self.send = send
        self.next = next
        self.close = close
    }
}

/// Connects to the broker that listens on a socket.
public typealias BrokerConnect = @Sendable (_ socket: URL) async throws(BrokerConnectFailure) -> BrokerLink

extension BrokerLink {
    /// The real connection: a unix socket, served only when the other end runs as this user.
    public static let connect: BrokerConnect = { socket async throws(BrokerConnectFailure) in try live(path: socket.path) }

    static func live(
        path: String, limits: BrokerChannel.Limits = .init(), peerUid: (Int32) -> uid_t? = BrokerSocket.uid(of:)
    ) throws(BrokerConnectFailure) -> BrokerLink {
        let channel: BrokerChannel
        do {
            channel = try BrokerChannel.connect(path: path, limits: limits, peerUid: peerUid)
        } catch {
            throw failure(error)
        }
        let maxBytes = limits.maxLineBytes
        // Once a read has ended the connection, a line that was already buffered is not handed out.
        let ended = Mutex(false)
        return BrokerLink(
            send: { message in
                // A message the broker could not read is never sent in part.
                guard let line = try? BrokerLine.encode(message, maxBytes: maxBytes) else { return channel.close() }
                channel.send(line)
            },
            next: {
                guard !ended.withLock({ $0 }), let line = await channel.readLine(),
                      let message = try? BrokerLine.decode(BrokerToHost.self, from: line, maxBytes: maxBytes)
                else {
                    ended.withLock { $0 = true }
                    channel.close()
                    return nil
                }
                return message
            },
            close: { channel.close() })
    }

    static func failure(_ error: BrokerSocketError) -> BrokerConnectFailure {
        switch error {
        case .system(call: "connect", code: ECONNREFUSED), .system(call: "connect", code: ENOENT): .gone
        case .system(_, let code): .failed(errno: code)
        case .invalidPath, .occupied, .alreadyRunning, .peerRejected: .rejected
        }
    }
}

/// A wait with an end: the host never waits for a broker, or for the program that starts
/// one, longer than it said it would.
enum BrokerDeadline {
    /// Resumes one continuation once, and cancels the tasks that raced for it.
    private final class Gate<Value: Sendable>: Sendable {
        private struct State {
            var continuation: CheckedContinuation<Value?, Never>?
            var tasks: [Task<Void, Never>] = []
        }

        private let state: Mutex<State>

        init(_ continuation: CheckedContinuation<Value?, Never>) {
            state = Mutex(State(continuation: continuation))
        }

        /// Starts the tasks that race. None of them can open the gate before all are known.
        func race(_ start: () -> [Task<Void, Never>]) {
            state.withLock { $0.tasks = start() }
        }

        func open(_ value: Value?) {
            let (continuation, tasks) = state.withLock { state in
                defer { state.continuation = nil }
                return (state.continuation, state.tasks)
            }
            continuation?.resume(returning: value)
            tasks.forEach { $0.cancel() }
        }
    }

    /// What `work` returns, or nil when `timeout` passes first on `clock`. The task that
    /// lost is cancelled and not waited for: `work` must end when it is cancelled, or it
    /// runs on by itself.
    static func first<Value: Sendable>(
        within timeout: Duration, clock: BrokerClock, _ work: @escaping @Sendable () async -> Value
    ) async -> Value? {
        await withCheckedContinuation { continuation in
            let gate = Gate(continuation)
            gate.race {
                [
                    Task { gate.open(await work()) },
                    Task {
                        guard (try? await clock.sleep(timeout)) != nil else { return }
                        gate.open(nil)
                    },
                ]
            }
        }
    }
}

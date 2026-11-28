import Foundation
import MCProtocol
import MCSocket

/// One connection's `watchHealth`: forwards every sample as `ServerMessage.health` until
/// `unwatchHealth`, a failed write, or the connection closing.
final class HealthWatch {
    static let unavailable = "health not available"

    private let monitor: HealthMonitor?
    private let connection: LineConnection
    private var task: Task<Void, Never>?

    init(monitor: HealthMonitor?, connection: LineConnection) {
        self.monitor = monitor
        self.connection = connection
    }

    /// True when `message` was a health message (handled here, never by the engine).
    func handle(_ message: ClientMessage) async -> Bool {
        switch message {
        case .watchHealth:
            await start()
            return true
        case .unwatchHealth:
            stop()
            return true
        default:
            return false
        }
    }

    /// Watching twice on one connection is one watch.
    private func start() async {
        guard let monitor else {
            await ControlServer.send(.error(Self.unavailable), on: connection)
            return
        }
        guard task == nil else { return }
        let stream = await monitor.watch()
        let connection = connection
        task = Task {
            var samples = stream.makeAsyncIterator()
            // Stops at a failed write too: the connection is going away.
            while let health = await samples.next(), await ControlServer.send(.health(health), on: connection) {}
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}

import Foundation
import MCProtocol

/// One connection's `watchHealth`: forwards every sample as `ServerMessage.health` until
/// `unwatchHealth` or the connection closing.
final class HealthWatch {
    static let unavailable = "health not available"

    private let monitor: HealthMonitor?
    private let writer: ClientWriter
    private var task: Task<Void, Never>?

    init(monitor: HealthMonitor?, writer: ClientWriter) {
        self.monitor = monitor
        self.writer = writer
    }

    /// Handles `watchHealth` and `unwatchHealth` (never the engine's business).
    func handle(_ message: ClientMessage) async {
        if case .watchHealth = message {
            await start()
        } else {
            stop()
        }
    }

    /// Watching twice on one connection is one watch.
    private func start() async {
        guard let monitor else {
            await writer.offer(ServerMessage.error(Self.unavailable).answering(.watchHealth))
            return
        }
        guard task == nil else { return }
        let stream = await monitor.watch()
        let writer = writer
        task = Task {
            var samples = stream.makeAsyncIterator()
            // A sample that finds no room is dropped: the next one replaces it anyway.
            while let health = await samples.next() {
                await writer.offer(.health(health), lane: .push)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}

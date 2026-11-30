import Foundation
import Synchronization
import Testing

/// Holds every thread of Dispatch's shared global pool, as many long-running children
/// once did when each run waited on one: blocks parked on `DispatchQueue.global()` until
/// `release()` or, at the latest, `limit`. `expired` says whether any block outlived the
/// test's own release, which means something the test awaited had to wait for the pool.
final class PoolHold: Sendable {
    /// More blocks than the pool may ever have threads (`kern.wq_max_constrained_threads`,
    /// read now), so some must wait for one.
    let blocks: Int
    private let gate = DispatchSemaphore(value: 0)
    private let state = Mutex((parked: 0, timedOut: false))
    private let finished = DispatchGroup()

    init(limit: Duration) throws {
        blocks = try #require(Self.poolLimit()) + 16
        let seconds = Double(limit.components.seconds)
        for _ in 0..<blocks {
            finished.enter()
            DispatchQueue.global().async { self.park(seconds: seconds) }
        }
    }

    /// The most threads Dispatch's shared pool runs at once in this process.
    static func poolLimit() -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.wq_max_constrained_threads", &value, &size, nil, 0) == 0, value > 0 else { return nil }
        return Int(value)
    }

    private func park(seconds: Double) {
        state.withLock { $0.parked += 1 }
        let expired = gate.wait(timeout: .now() + seconds) == .timedOut
        state.withLock { $0.timedOut = $0.timedOut || expired }
        finished.leave()
    }

    var parked: Int { state.withLock { $0.parked } }
    var expired: Bool { state.withLock { $0.timedOut } }

    /// Waits until the pool stops giving threads to the parked blocks (no new one for 50 polls
    /// in a row), then requires that some are still waiting for one: the pool is full, and
    /// stays full until `release()`. On any throw (a pool with room, or the test cancelled
    /// while it waits) the pool is let go first.
    func requireSaturated() async throws {
        do {
            var (last, steady, polls) = (-1, 0, 0)
            while steady < 50, polls < 6_000 {
                try await Task.sleep(for: .milliseconds(10))
                let now = parked
                (last, steady, polls) = (now, now == last ? steady + 1 : 0, polls + 1)
            }
            try #require(parked < blocks, "the pool ran all \(blocks) blocks: it was never full")
        } catch {
            await release()
            throw error
        }
    }

    /// Lets every block go and waits until they have, so no later test finds the pool held.
    func release() async {
        for _ in 0..<blocks { gate.signal() }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread { [finished] in
                finished.wait()
                done.resume()
            }
        }
    }
}

import Foundation
import Synchronization
import Testing
@testable import MCHost

/// How long a broker test waits for a read, or for a deadline to close a connection, before it
/// gives up. Only a hang guard: a busy machine never comes near it. The suites that read
/// through it have a `.timeLimit` of 3 minutes, above it, so the cap ends a hang first.
let brokerReadCap: Duration = .seconds(120)

/// Waits for `wait`, which ends only when data arrives or the connection closes. When it still
/// waits after `brokerReadCap`, or the test is cancelled (its `.timeLimit`), `wake` ends it
/// (closing the connection) and an issue is recorded. So a deadline that never fires fails the
/// test instead of hanging the whole run: a blocking read ignores cancellation by itself.
func bounded<T: Sendable>(wake: @escaping @Sendable () -> Void, _ wait: () async -> T) async -> T {
    let guardRead = ReadGuard()
    let value = await withTaskGroup(of: Void.self) { group in
        group.addTask {
            try? await Task.sleep(for: brokerReadCap)
            if guardRead.giveUp() { wake() }
        }
        let value = await wait()
        guardRead.finish()
        group.cancelAll()
        return value
    }
    if guardRead.gaveUp { Issue.record("a read still waited after \(brokerReadCap) or at the time limit") }
    return value
}

/// The next line of `channel`, bounded (`bounded(wake:_:)`).
func boundedLine(_ channel: BrokerChannel) async -> Data? {
    await bounded(wake: { channel.close() }) { await channel.readLine() }
}

/// Whether the wait ended by itself or was given up.
private final class ReadGuard: Sendable {
    private let state = Mutex((done: false, gaveUp: false))

    var gaveUp: Bool { state.withLock { $0.gaveUp } }

    func finish() { state.withLock { $0.done = true } }

    /// True, once, when the wait has not ended: the caller then wakes it.
    func giveUp() -> Bool {
        state.withLock { current in
            guard !current.done else { return false }
            current.gaveUp = true
            return true
        }
    }
}

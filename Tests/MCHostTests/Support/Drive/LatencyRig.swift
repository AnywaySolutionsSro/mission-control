import Foundation
import MCCore
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// Time a test moves by hand, for everything on the latency paths that waits: the engine's
/// clock, its flush of streamed text (`DriveState.flushWait`), and the timeline service's
/// pacing clock and tick. A sleeper wakes once the time passes its deadline, or at once when
/// its task is cancelled (as `Task.sleep` does).
final class VirtualTime: Sendable {
    private struct Sleeper {
        let deadline: Duration
        let tag: String
        let wake: CheckedContinuation<Void, Never>
    }

    private struct State {
        var elapsed: Duration = .zero
        var sleepers: [UUID: Sleeper] = [:]
        var cancelled: Set<UUID> = []
    }

    private let state = Mutex(State())
    private let base = ContinuousClock.now
    /// The engine's clock, moved with the rest once attached.
    private let date = Mutex<TestDate?>(nil)

    func attach(_ engineDate: TestDate) {
        date.withLock { $0 = engineDate }
    }

    var elapsed: Duration { state.withLock { $0.elapsed } }
    var instant: ContinuousClock.Instant { base + elapsed }

    /// How many sleepers with `tag` wait.
    /// When each sleeper with `tag` wakes, as time since the start, earliest first.
    func deadlines(_ tag: String) -> [Duration] {
        state.withLock { $0.sleepers.values.filter { $0.tag == tag }.map(\.deadline).sorted() }
    }

    func sleeping(_ tag: String) -> Int {
        state.withLock { $0.sleepers.values.filter { $0.tag == tag }.count }
    }

    func sleep(_ duration: Duration, tag: String) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (wake: CheckedContinuation<Void, Never>) in
                let now = state.withLock { state -> Bool in
                    if state.cancelled.remove(id) != nil { return true }
                    state.sleepers[id] = Sleeper(deadline: state.elapsed + duration, tag: tag, wake: wake)
                    return false
                }
                if now { wake.resume() }
            }
        } onCancel: {
            let sleeper = state.withLock { state -> Sleeper? in
                if let sleeper = state.sleepers.removeValue(forKey: id) { return sleeper }
                state.cancelled.insert(id)
                return nil
            }
            sleeper?.wake.resume()
        }
    }

    /// Moves the time on and wakes every sleeper now due; returns the tags woken.
    @discardableResult
    func advance(_ duration: Duration) -> [String] {
        date.withLock { $0 }?.advance(by: Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
        let due = state.withLock { state -> [Sleeper] in
            state.elapsed += duration
            let due = state.sleepers.filter { $0.value.deadline <= state.elapsed }
            due.keys.forEach { state.sleepers.removeValue(forKey: $0) }
            return Array(due.values)
        }
        due.forEach { $0.wake.resume() }
        return due.map(\.tag)
    }
}

/// A Claude process a test speaks for: it answers the driver's `initialize` as the recorded
/// turn does, records every line the driver writes, and delivers each line the test feeds,
/// in order, on the one stream the driver reads.
final class FeedTransport: AgentTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<TransportEvent>.Continuation?
    private var lines: [JSONValue] = []
    private var ready = false
    /// The recorded answer to `initialize`, with `${rid}` for its request id.
    private static let initialized: JSONValue = {
        guard case .send(let value, _) = AgentScript.fixture("claude/turn").steps[2] else { return .null }
        return value
    }()

    var written: [JSONValue] { lock.withLock { lines } }
    /// The driver's `initialize` was answered.
    var isReady: Bool { lock.withLock { ready } }

    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> {
        let (stream, continuation) = AsyncStream<TransportEvent>.makeStream()
        lock.withLock { self.continuation = continuation }
        return stream
    }

    func write(_ line: Data) async throws(TransportFailure) {
        let value = (try? JSONDecoder().decode(JSONValue.self, from: line)) ?? .string(String(decoding: line, as: UTF8.self))
        lock.withLock { lines.append(value) }
        guard value["type"] == "control_request", value["request"]?["subtype"] == "initialize",
              let rid = value["request_id"] else { return }
        let answer = ScriptValues.substitute(Self.initialized, ["rid": rid]).0
        feed(ScriptMatcher.text(answer))
        lock.withLock { ready = true }
    }

    /// One line from the agent.
    func feed(_ line: String) {
        lock.withLock { continuation }?.yield(.line(Data(line.utf8)))
    }

    /// The written lines that are control requests of `subtype`.
    func requests(_ subtype: String) -> [JSONValue] {
        written.filter { $0["type"] == "control_request" && $0["request"]?["subtype"] == .string(subtype) }
    }

    func closeInput() async {
        finish()
    }

    func stop(grace: Duration) async -> AgentExit {
        finish()
        return ScriptedTransport.requestedExit
    }

    func identity() async -> ProcessIdentity? {
        lock.withLock { continuation == nil ? nil : ScriptedTransport.defaultIdentity }
    }

    private func finish() {
        let ending = lock.withLock { () -> AsyncStream<TransportEvent>.Continuation? in
            defer { continuation = nil }
            return continuation
        }
        ending?.yield(.exited(ScriptedTransport.requestedExit))
        ending?.finish()
    }
}

extension HostEngine {
    /// Test seam: scheduled flushes wait on `wait` instead of sleeping.
    func useFlushWait(_ wait: @escaping @Sendable (Duration) async -> Void) {
        drive.flushWait = wait
    }

    /// The raw bytes of streamed text the session's live timeline holds.
    func streamedBytes(of sessionId: String) -> Int {
        drive.timelines[sessionId]?.rawBytes ?? 0
    }

    /// A flush of the session's streamed text is scheduled and has not started.
    func flushScheduled(for sessionId: String) -> Bool {
        drive.flushes[sessionId] != nil
    }
}

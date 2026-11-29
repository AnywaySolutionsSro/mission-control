import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A Mac that sleeps: the wall clock jumps, the awake clock does not.
final class SleepingClock: Sendable {
    private let state = Mutex((wall: Date(timeIntervalSince1970: 1_800_000_000), awake: Date(timeIntervalSinceReferenceDate: 1_000)))

    var wall: Date { state.withLock { $0.wall } }
    var awake: SleepSafeClock { SleepSafeClock { self.state.withLock { $0.awake } } }

    func sleepSystem(for duration: Duration) {
        state.withLock { $0.wall += Self.seconds(duration) }
    }

    func advanceAwake(by duration: Duration) {
        state.withLock {
            $0.wall += Self.seconds(duration)
            $0.awake += Self.seconds(duration)
        }
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        TimeInterval(duration.components.seconds) + TimeInterval(duration.components.attoseconds) / 1e18
    }
}

/// Spec §7a row 5: the Studio sleeps and wakes. Sessions continue, no request times out
/// because of the sleep, and the Studio stays awake while a turn runs.
@Suite(.timeLimit(.minutes(1))) struct SleepWakeTests {
    /// Longer than a few deadline checks (`ClaudeSession.maxTick`).
    static let checks: Duration = .milliseconds(350)

    @Test func sleepDoesNotFireRequestTimeouts() async throws {
        let clock = SleepingClock()
        let transport = HandTransport()
        let session = ClaudeSession(
            spec: SessionHarness.spec(), transport: transport, clock: { clock.wall }, awake: clock.awake, log: { _ in })
        let starting = Task { try await session.start() }
        await SessionHarness.eventually("initialize") { transport.written.count == 1 }
        answer(transport, SessionHarness.reply)
        try await starting.value

        let pending = Task { try await session.apply(.model("opus")) }
        await SessionHarness.eventually("set_model") { transport.written.count == 2 }
        clock.sleepSystem(for: .seconds(3_600))
        try await Task.sleep(for: Self.checks)
        clock.advanceAwake(by: .seconds(1))
        answer(transport, "{}")
        #expect(try await pending.value == ())

        // Awake time past the deadline still times a request out.
        let late = Task { try await session.apply(.model("sonnet")) }
        await SessionHarness.eventually("the second set_model") { transport.written.count == 3 }
        clock.advanceAwake(by: .seconds(31))
        await #expect(throws: AgentFailure.timedOut("set_model")) { try await late.value }
        _ = await session.stop()
    }

    @Test func codexRequestsWaitOutTheSleepToo() async throws {
        let clock = SleepingClock()
        let transport = CodexHandTransport()
        let session = CodexSession(
            spec: CodexHarness.spec(), transport: transport, clock: { clock.wall }, awake: clock.awake, log: { _ in })
        try await session.start()
        transport.silence()
        let sending = Task { try await session.send(codexInput("go")) }
        #expect(await codexEventually { transport.written.contains { $0["method"] == "turn/start" } })
        clock.sleepSystem(for: .seconds(3_600))
        try await Task.sleep(for: Self.checks)
        clock.advanceAwake(by: .seconds(1))
        let id = try #require(transport.written.last { $0["method"] == "turn/start" }?["id"])
        transport.feed(["id": id, "result": ["turn": ["id": "turn-1"]]])
        #expect(try await sending.value == .startedTurn)
        _ = await session.stop()
    }

    @Test func codexHistoryWaitsOutTheSleep() async throws {
        let clock = SleepingClock()
        let transport = CodexHandTransport()
        let session = CodexSession(
            spec: CodexHarness.spec(), transport: transport, clock: { clock.wall }, awake: clock.awake, log: { _ in })
        try await session.start()
        transport.silence()
        let reading = Task { try await session.history() }
        #expect(await codexEventually { transport.written.contains { $0["method"] == "thread/turns/list" } })
        clock.sleepSystem(for: .seconds(3_600))
        try await Task.sleep(for: Self.checks)
        clock.advanceAwake(by: .seconds(1))
        let id = try #require(transport.written.last { $0["method"] == "thread/turns/list" }?["id"])
        transport.feed(["id": id, "result": ["data": []]])
        #expect(try await reading.value.isEmpty)
        _ = await session.stop()
    }

    /// Bounded work waits on awake time: the bound's sleep is what decides, never wall time.
    @Test func boundedWorkWaitsOnAwakeTime() async {
        // An awake clock that has not reached the bound: slow work still finishes.
        let (never, _) = AsyncStream<Void>.makeStream()
        let asleep: @Sendable (Duration) async throws -> Void = { _ in
            for await _ in never {}
            throw CancellationError()
        }
        let slow = await BoundedWork.run(within: .milliseconds(1), sleep: asleep) { () -> Int in
            try? await Task.sleep(for: .milliseconds(100))
            return 7
        }
        guard case .finished(7) = slow else { Issue.record("the value was expected"); return }
        // Once awake time passes the bound, work that never ends is late.
        let stuck = await BoundedWork.run(within: .seconds(3_600), sleep: { _ in }) { () -> Int in
            await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
            return 1
        }
        guard case .late = stuck else { Issue.record("late was expected"); return }
        try? await BoundedWork.suspendingSleep(.milliseconds(1))
        let broker = BrokerClock.live
        try? await broker.sleep(.milliseconds(1))
        #expect(broker.now() >= .milliseconds(1))
    }

    @Test func theLiveRuntimeMeasuresDeadlinesOnTheAwakeClock() {
        // CLOCK_UPTIME_RAW: it moves forward, and never with the wall clock's jumps.
        let first = SleepSafeClock.system.now()
        let second = SleepSafeClock.system.now()
        #expect(second >= first)
        #expect(abs(first.timeIntervalSinceNow) > 1)
        let wall = SleepSafeClock.following { Date(timeIntervalSince1970: 7) }
        #expect(wall.now() == Date(timeIntervalSince1970: 7))
    }

    @Test func theStudioStaysAwakeWhileATurnRuns() async throws {
        let stub = StubAgent()
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        let assertions = RecordingAssertions()
        let keepAwake = KeepAwake(assertions: assertions, enabled: true)
        let following = Task { await keepAwake.follow(await h.engine.subscribe(from: nil)) }
        defer { following.cancel() }
        let id = try await h.start()
        #expect(await eventually { !(await keepAwake.isHolding) })
        stub.emit(.turnStarted(id: "t1"))
        #expect(await eventually { await keepAwake.isHolding })
        // Waiting on the user mid-turn still holds: the turn runs.
        stub.emit(.approval(Asked.tool()))
        #expect(await eventually { await h.status(id) == .waitingOnMe })
        #expect(await keepAwake.isHolding)
        stub.emit(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        #expect(await eventually { !(await keepAwake.isHolding) })
        #expect(assertions.held.isEmpty)
    }

    private func answer(_ transport: HandTransport, _ response: String) {
        let id = transport.written.last?["request_id"]?.stringValue ?? ""
        transport.send(#"{"type":"control_response","response":{"subtype":"success","request_id":"\#(id)","response":\#(response)}}"#)
    }
}

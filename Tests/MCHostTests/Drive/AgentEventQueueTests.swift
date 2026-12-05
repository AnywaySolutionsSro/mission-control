import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The bounded queue between a driver and its consumer.
@Suite(.timeLimit(.minutes(1)))
struct AgentEventQueueTests {
    private func notice(_ number: Int) -> AgentEvent { .notice(.oversizedLine(number)) }

    @Test func eventsComeOutInOrderAndTheStreamEndsAfterFinish() async {
        let queue = AgentEventQueue(limit: 8)
        queue.append((0..<5).map(notice))
        queue.finish()
        queue.append([notice(99)])
        var seen: [AgentEvent] = []
        while let event = await queue.next() { seen.append(event) }
        #expect(seen == (0..<5).map(notice))
        #expect(await queue.next() == nil)
    }

    @Test func aWaitingConsumerGetsTheNextEventAndNilAtTheEnd() async {
        let queue = AgentEventQueue(limit: 8)
        let first = Task { await queue.next() }
        try? await Task.sleep(for: .milliseconds(20))
        queue.append([notice(1), notice(2)])
        #expect(await first.value == notice(1))
        #expect(await queue.next() == notice(2))
        let last = Task { await queue.next() }
        try? await Task.sleep(for: .milliseconds(20))
        queue.finish()
        #expect(await last.value == nil)
    }

    @Test func aFullQueueHoldsTheDriverUntilTheConsumerMakesRoom() async {
        let queue = AgentEventQueue(limit: 2)
        await queue.room()
        queue.append([notice(1), notice(2), notice(3)])
        #expect(queue.count == 3)
        let driver = Task { await queue.room() }
        await SessionHarness.eventually("the driver waits") { queue.waitingWriters == 1 }
        #expect(await queue.next() == notice(1))
        // Two still wait: no room yet.
        #expect(queue.waitingWriters == 1)
        #expect(await queue.next() == notice(2))
        await driver.value
        #expect(queue.waitingWriters == 0)
        #expect(queue.count == 1)
    }

    @Test func manyEventsPassThroughWithoutTheQueueGrowing() async {
        let queue = AgentEventQueue(limit: 4)
        let driver = Task {
            for number in 0..<1_000 {
                await queue.room()
                queue.append([notice(number)])
            }
            queue.finish()
        }
        var seen = 0
        while let event = await queue.next() {
            #expect(event == notice(seen))
            #expect(queue.count <= 4)
            seen += 1
        }
        await driver.value
        #expect(seen == 1_000)
    }

    @Test(arguments: ["drain", "finish", "abandon"])
    func aStoppingDriverNeverWaitsForRoom(how: String) async {
        let queue = AgentEventQueue(limit: 1)
        queue.append([notice(1)])
        let driver = Task { await queue.room() }
        await SessionHarness.eventually("the driver waits") { queue.waitingWriters == 1 }
        switch how {
        case "drain": queue.drain()
        case "finish": queue.finish()
        default: queue.abandon()
        }
        await driver.value
        await queue.room()
        #expect(queue.waitingWriters == 0)
    }

    @Test func anAbandonedQueueDropsWhatWaitsAndWhatComes() async {
        let queue = AgentEventQueue(limit: 8)
        queue.append([notice(1)])
        queue.abandon()
        queue.append([notice(2)])
        #expect(queue.count == 0)
        #expect(await queue.next() == nil)
        let waiting = AgentEventQueue(limit: 8)
        let reader = Task { await waiting.next() }
        try? await Task.sleep(for: .milliseconds(20))
        waiting.abandon()
        #expect(await reader.value == nil)
    }

    @Test func abandoningRunsItsHandlerOnce() {
        let queue = AgentEventQueue(limit: 8)
        let calls = SessionLog()
        queue.whenAbandoned { calls.add("abandoned") }
        queue.abandon()
        queue.abandon()
        #expect(calls.lines == ["abandoned"])
        // Without a handler there is nothing to run.
        AgentEventQueue(limit: 8).abandon()
    }

    @Test func boundedWorkReturnsTheValueOrStopsWaiting() async {
        let quick = await BoundedWork.run(within: .seconds(30)) { 7 }
        guard case .finished(7) = quick else { Issue.record("the value was expected"); return }
        // Work that never ends, even when cancelled: the caller is released by the bound alone.
        let started = ContinuousClock.now
        let stuck = await BoundedWork.run(within: .milliseconds(30)) { () -> Int in
            await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
            return 1
        }
        guard case .late = stuck else { Issue.record("late was expected"); return }
        #expect(ContinuousClock.now - started < .seconds(120))
    }
}

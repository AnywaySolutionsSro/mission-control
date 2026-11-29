import Foundation
import MCProtocol
import Testing
@testable import MCHost

@Suite struct CodexEventQueueTests {
    private static func delta(_ index: Int) -> AgentEvent { .textDelta(itemId: "m", text: String(index)) }

    @Test func eventsComeOutInOrderAndTheStreamEndsAfterTheLast() async {
        let queue = CodexEventQueue(limit: 4)
        queue.append((0..<10).map(Self.delta))
        #expect(queue.count == 10)
        queue.finish()
        var seen: [AgentEvent] = []
        while let event = await queue.next() { seen.append(event) }
        #expect(seen == (0..<10).map(Self.delta))
        #expect(queue.count == 0)
        // Nothing is added after the end.
        queue.append([Self.delta(11)])
        #expect(await queue.next() == nil)
    }

    @Test func aWaitingConsumerGetsTheNextEventAtOnce() async {
        let queue = CodexEventQueue(limit: 4)
        async let first = queue.next()
        try? await Task.sleep(for: .milliseconds(20))
        queue.append([Self.delta(1), Self.delta(2)])
        #expect(await first == Self.delta(1))
        #expect(await queue.next() == Self.delta(2))
        async let last = queue.next()
        try? await Task.sleep(for: .milliseconds(20))
        queue.finish()
        #expect(await last == nil)
    }

    @Test func oneConsumerReads() async {
        let queue = CodexEventQueue(limit: 4)
        let outcomes = await withTaskGroup(of: AgentEvent?.self) { group in
            group.addTask { await queue.next() }
            group.addTask { await queue.next() }
            // One waits; the other is told there is nothing for it.
            let first = await group.next() ?? Self.delta(-1)
            queue.append([Self.delta(1)])
            let second = await group.next() ?? Self.delta(-1)
            return [first, second]
        }
        #expect(outcomes == [nil, Self.delta(1)])
    }

    @Test func theWriterWaitsWhileTheQueueIsFull() async {
        let queue = CodexEventQueue(limit: 3)
        await queue.room()
        queue.append((0..<3).map(Self.delta))
        let waited = Task {
            await queue.room()
            return queue.count
        }
        #expect(await codexEventually { queue.waitingWriters == 1 })
        #expect(await queue.next() == Self.delta(0))
        // Room came when the consumer took one.
        #expect(await waited.value <= 2)
        #expect(queue.waitingWriters == 0)
    }

    @Test func drainingFinishingAndAbandoningAllLetTheWriterGo() async {
        for release in [CodexEventQueue.drain, CodexEventQueue.finish, CodexEventQueue.abandon] {
            let queue = CodexEventQueue(limit: 1)
            queue.append([Self.delta(0)])
            let waiting = Task { await queue.room() }
            #expect(await codexEventually { queue.waitingWriters == 1 })
            release(queue)()
            await waiting.value
            // And no later writer waits either.
            await queue.room()
            #expect(queue.waitingWriters == 0)
        }
    }

    @Test func anAbandonedQueueDropsWhatWaitsAndWhatComes() async {
        let queue = CodexEventQueue(limit: 4)
        queue.append((0..<3).map(Self.delta))
        queue.abandon()
        #expect(queue.count == 0)
        queue.append([Self.delta(9)])
        #expect(queue.count == 0)
        #expect(await queue.next() == nil)
        let idle = CodexEventQueue(limit: 4)
        async let waiting = idle.next()
        try? await Task.sleep(for: .milliseconds(20))
        idle.abandon()
        #expect(await waiting == nil)
    }

    /// Taking an event costs the same whatever waits behind it: twice the events, about twice the work.
    @Test func takingEventsDoesNotCopyTheQueueEachTime() async {
        func drain(_ count: Int) async -> Duration {
            let queue = CodexEventQueue(limit: 8)
            queue.append((0..<count).map(Self.delta))
            let clock = ContinuousClock()
            let start = clock.now
            for _ in 0..<count { _ = await queue.next() }
            return clock.now - start
        }
        _ = await drain(2_000)
        let small = await drain(20_000)
        let large = await drain(40_000)
        #expect(large < small * 8)
    }
}

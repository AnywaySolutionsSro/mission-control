import Foundation
import Synchronization
import Testing
@testable import MCHost

/// F2: stdout is cut into lines without ever holding more than one line's limit in memory.
struct BoundedLineReaderTests {
    /// Feeds each chunk and returns everything emitted, `finish` included.
    static func read(_ chunks: [Data], maxLineBytes: Int = 8, finish: Bool = true) -> [TransportEvent] {
        var reader = BoundedLineReader(maxLineBytes: maxLineBytes)
        var events: [TransportEvent] = []
        for chunk in chunks {
            chunk.withUnsafeBytes { bytes in reader.feed(bytes) { events.append($0) } }
        }
        if finish { reader.finish { events.append($0) } }
        return events
    }

    static func line(_ text: String) -> TransportEvent { .line(Data(text.utf8)) }

    @Test func linesComeOutWithoutTheirNewline() {
        #expect(Self.read([Data("a\nbc\n".utf8)]) == [Self.line("a"), Self.line("bc")])
    }

    @Test func aLineSplitAcrossChunksIsJoined() {
        #expect(Self.read([Data("ab".utf8), Data("c".utf8), Data("d\ne".utf8), Data("\n".utf8)]) == [Self.line("abcd"), Self.line("e")])
    }

    @Test func emptyLinesAndEmptyChunksAreKept() {
        #expect(Self.read([Data(), Data("\n\na\n".utf8), Data()]) == [Self.line(""), Self.line(""), Self.line("a")])
        var reader = BoundedLineReader(maxLineBytes: 8)
        var events: [TransportEvent] = []
        reader.feed(UnsafeRawBufferPointer(start: nil, count: 0)) { events.append($0) }
        #expect(events.isEmpty)
    }

    @Test func aLineOfExactlyTheLimitPassesAndOneByteMoreIsDropped() {
        #expect(Self.read([Data("12345678\n123456789\nok\n".utf8)]) == [Self.line("12345678"), .oversizedLine(bytes: 9), Self.line("ok")])
    }

    @Test func anOverlongLineIsCountedAcrossChunksAndTheNextLineSurvives() {
        let chunks = [Data("1234".utf8), Data("5678".utf8), Data("9".utf8), Data(repeating: 0x78, count: 100), Data("z\nok\n".utf8)]
        #expect(Self.read(chunks) == [.oversizedLine(bytes: 110), Self.line("ok")])
    }

    @Test func aLineThatNeverEndsHoldsNoMemoryAndIsReportedAtTheEnd() {
        var reader = BoundedLineReader(maxLineBytes: 16)
        var events: [TransportEvent] = []
        let chunk = Data(repeating: 0x41, count: 1_000)
        for _ in 0..<1_000 { chunk.withUnsafeBytes { bytes in reader.feed(bytes) { events.append($0) } } }
        #expect(events.isEmpty)
        #expect(reader.bufferedBytes == 0)
        reader.finish { events.append($0) }
        #expect(events == [.oversizedLine(bytes: 1_000_000)])
    }

    @Test func invalidUTF8AndControlBytesPassThroughUntouched() {
        let bytes = Data([0xFF, 0xFE, 0x00, 0x1B, 0x0D])
        #expect(Self.read([bytes + Data([0x0A])]) == [.line(bytes)])
    }

    @Test func anUnfinishedLastLineIsEmittedOnlyByFinish() {
        #expect(Self.read([Data("a\nrest".utf8)], finish: false) == [Self.line("a")])
        #expect(Self.read([Data("a\nrest".utf8)]) == [Self.line("a"), Self.line("rest")])
        #expect(Self.read([Data("a\n".utf8)]) == [Self.line("a")])
    }
}

/// F2: the queue between the reader thread and the driver. A full queue blocks the reader,
/// which is what makes the pipe push back on the agent.
@Suite(.timeLimit(.minutes(1)))
struct BoundedLineReaderQueueTests {
    static func line(_ text: String) -> TransportEvent { .line(Data(text.utf8)) }

    /// Set once a producer thread has pushed everything.
    final class Done: Sendable {
        private let flag = Mutex(false)

        var isSet: Bool { flag.withLock { $0 } }

        func set() { flag.withLock { $0 = true } }

        /// True once set; false when that takes longer than ten seconds.
        func wait() async throws -> Bool {
            for _ in 0..<1_000 where !isSet { try await Task.sleep(for: .milliseconds(10)) }
            return isSet
        }
    }

    /// Pushes `events` from a thread of its own.
    static func produce(_ events: [TransportEvent], into queue: LineQueue) -> Done {
        let done = Done()
        Thread.detachNewThread {
            for event in events { queue.push(event) }
            done.set()
        }
        return done
    }

    /// Long enough for a producer that is not blocked to have gone on.
    static func settle() async throws { try await Task.sleep(for: .milliseconds(150)) }

    /// True once `condition` holds; false when it does not within ten seconds.
    static func eventually(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<1_000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    @Test func eventsComeOutInOrderAndTheLastOneEndsTheQueue() async {
        let queue = LineQueue(maxLines: 8, maxBytes: 64)
        for text in ["a", "b", "c"] { queue.push(Self.line(text)) }
        queue.finish(with: .oversizedLine(bytes: 1))
        #expect(await queue.next() == Self.line("a"))
        #expect(await queue.next() == Self.line("b"))
        #expect(await queue.next() == Self.line("c"))
        #expect(await queue.next() == .oversizedLine(bytes: 1))
        #expect(await queue.next() == nil)
        #expect(await queue.next() == nil)
    }

    @Test func aFullQueueBlocksTheProducerUntilAReaderTakesOne() async throws {
        let queue = LineQueue(maxLines: 2, maxBytes: 64)
        let done = Self.produce(["a", "b", "c"].map(Self.line), into: queue)
        #expect(try await Self.eventually { queue.count == 2 })
        try await Self.settle()
        #expect(queue.count == 2)
        #expect(!done.isSet)
        #expect(await queue.next() == Self.line("a"))
        #expect(try await done.wait())
        #expect(queue.count == 2)
        #expect(await queue.next() == Self.line("b"))
        #expect(await queue.next() == Self.line("c"))
    }

    @Test func theByteLimitBlocksTooButOneLineAlwaysFits() async throws {
        let queue = LineQueue(maxLines: 100, maxBytes: 10)
        let big = Self.line(String(repeating: "x", count: 50))
        let done = Self.produce([big, Self.line("12345678"), Self.line("abcdefgh")], into: queue)
        #expect(try await Self.eventually { queue.count == 1 })
        try await Self.settle()
        #expect(queue.count == 1)
        #expect(await queue.next() == big)
        #expect(try await Self.eventually { queue.count == 1 })
        try await Self.settle()
        #expect(queue.count == 1)
        #expect(!done.isSet)
        #expect(await queue.next() == Self.line("12345678"))
        #expect(await queue.next() == Self.line("abcdefgh"))
        #expect(try await done.wait())
        #expect(queue.count == 0)
    }

    @Test func aWaitingReaderGetsTheNextPush() async throws {
        let queue = LineQueue(maxLines: 2, maxBytes: 64)
        async let first = queue.next()
        #expect(try await Self.eventually { queue.waitingReaders == 1 })
        queue.push(Self.line("late"))
        #expect(await first == Self.line("late"))
        #expect(queue.count == 0)
    }

    @Test func aWaitingReaderGetsTheLastEvent() async throws {
        let queue = LineQueue(maxLines: 2, maxBytes: 64)
        async let first = queue.next()
        #expect(try await Self.eventually { queue.waitingReaders == 1 })
        queue.finish(with: .oversizedLine(bytes: 7))
        #expect(await first == .oversizedLine(bytes: 7))
        #expect(await queue.next() == nil)
    }

    @Test func ofTwoWaitingReadersOneGetsTheLastEventAndTheOtherTheEnd() async throws {
        let queue = LineQueue(maxLines: 2, maxBytes: 64)
        async let first = queue.next()
        async let second = queue.next()
        #expect(try await Self.eventually { queue.waitingReaders == 2 })
        queue.finish(with: .oversizedLine(bytes: 7))
        let results = await [first, second]
        #expect(results.contains(.oversizedLine(bytes: 7)))
        #expect(results.contains(nil))
    }

    @Test func theLastEventIsAcceptedEvenWhenTheQueueIsFull() async {
        let queue = LineQueue(maxLines: 1, maxBytes: 1)
        queue.push(Self.line("a"))
        queue.finish(with: .oversizedLine(bytes: 2))
        #expect(queue.count == 2)
        #expect(await queue.next() == Self.line("a"))
        #expect(await queue.next() == .oversizedLine(bytes: 2))
    }

    @Test func abandoningDropsEverythingAndNeverBlocksAgain() async throws {
        let queue = LineQueue(maxLines: 1, maxBytes: 64)
        let done = Self.produce(["a", "b", "c", "d"].map(Self.line), into: queue)
        #expect(try await Self.eventually { queue.count == 1 })
        try await Self.settle()
        #expect(!done.isSet)
        queue.abandon()
        #expect(try await done.wait())
        #expect(queue.count == 0)
        queue.finish(with: .oversizedLine(bytes: 1))
        #expect(queue.count == 0)
        #expect(await queue.next() == nil)
    }

    @Test func abandoningWakesAWaitingReader() async throws {
        let queue = LineQueue(maxLines: 1, maxBytes: 64)
        async let first = queue.next()
        #expect(try await Self.eventually { queue.waitingReaders == 1 })
        queue.abandon()
        #expect(await first == nil)
    }

    @Test func manyLinesThroughASmallQueueStayInOrder() async {
        let queue = LineQueue(maxLines: 3, maxBytes: 1 << 20)
        let expected = (0..<5_000).map { Self.line(String($0)) }
        Thread.detachNewThread {
            for event in expected { queue.push(event) }
            queue.finish(with: .oversizedLine(bytes: 0))
        }
        var seen: [TransportEvent] = []
        while let event = await queue.next() { seen.append(event) }
        #expect(seen == expected + [.oversizedLine(bytes: 0)])
    }
}

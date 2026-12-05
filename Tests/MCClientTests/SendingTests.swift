import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCClient

@Suite struct SendQueueTests {
    private func line(_ text: String) -> Data { Data((text + "\n").utf8) }

    @Test func aPingGoesFirstAndUploadsLast() {
        var queue = SendQueue()
        #expect(queue.isEmpty)
        let nothing = queue.next()
        #expect(nothing == nil)
        let taken = [("chunk 1", true), ("text", false), ("chunk 2", true), ("interrupt", false)].map {
            queue.enqueue(line($0.0), bulk: $0.1)
        }
        #expect(taken == [true, true, true, true])
        queue.setPing(line("ping 1"))
        queue.setPing(line("ping 2"))
        #expect(!queue.isEmpty)
        var order: [Data] = []
        while let next = queue.next() { order.append(next) }
        // Only the newest ping; text before the interrupt that follows it; chunks in order.
        #expect(order == ["ping 2", "text", "interrupt", "chunk 1", "chunk 2"].map(line))
        #expect(queue.bytes == 0)
    }

    @Test func aFullQueueRefusesAndAnEmptyOneTakesAnyLine() {
        var queue = SendQueue(limitBytes: 10)
        let first = [(50, true), (1, false)].map { queue.enqueue(Data(count: $0.0), bulk: $0.1) }
        #expect(first == [true, false])
        queue.setPing(line("ping"))
        #expect(queue.bytes == 50)
        let drained = [queue.next(), queue.next()]
        #expect(drained == [line("ping"), Data(count: 50)])
        let second = [(6, false), (4, false), (1, true)].map { queue.enqueue(Data(count: $0.0), bulk: $0.1) }
        #expect(second == [true, true, false])
        #expect(SendQueue().limitBytes == HostConnection.defaultSendLimitBytes)
    }

    @Test func onlyAttachmentMessagesAreBulk() {
        let id = UUID()
        let bulk: [ClientMessage] = [
            .beginAttachment(uploadId: id, sessionId: "s", name: "a", sizeBytes: 1, sha256: ""),
            .attachmentChunk(uploadId: id, index: 0, data: Data()), .endAttachment(uploadId: id), .cancelAttachment(uploadId: id),
        ]
        #expect(bulk.filter { !$0.isBulkUpload }.isEmpty)
        let other: [ClientMessage] = [.ping(nonce: 1), .interrupt(sessionId: "s"), .decide(id: id, verdict: .allow, message: nil)]
        #expect(other.filter { $0.isBulkUpload }.isEmpty)
    }
}

@Suite struct ChunkPacerTests {
    /// The first chunk is small, so the first line of a transfer does not hold up a slow
    /// link either; a fast link is at full size after five.
    @Test func aFastLinkReachesFullChunksInFiveSteps() {
        var pacer = ChunkPacer(maximumBytes: 512 * 1024)
        var sizes = [pacer.bytes]
        for _ in 1...6 {
            pacer.record(bytes: pacer.bytes, took: .milliseconds(5))
            sizes.append(pacer.bytes)
        }
        #expect(sizes == [16, 32, 64, 128, 256, 512, 512].map { $0 * 1024 })
        // A clock that did not move counts as fast.
        var frozen = ChunkPacer(maximumBytes: 512 * 1024)
        frozen.record(bytes: frozen.bytes, took: .zero)
        #expect(frozen.bytes == 32 * 1024)
    }

    /// The degraded link, about 100 KB/s: chunks settle near a quarter second of it, so an
    /// approval waits for 25 KB, not for 512 KiB.
    @Test func aSlowLinkGetsChunksOfAQuarterSecond() {
        var pacer = ChunkPacer(maximumBytes: 512 * 1024)
        for _ in 1...6 {
            pacer.record(bytes: pacer.bytes, took: .seconds(1) * (Double(pacer.bytes) / 100_000))
        }
        #expect((24_000...26_000).contains(pacer.bytes))
        // Never below the minimum, however slow.
        pacer.record(bytes: pacer.bytes, took: .seconds(60))
        #expect(pacer.bytes == ChunkPacer.minimumBytes)
        // An empty answer (end of file) says nothing about the link.
        pacer.record(bytes: 0, took: .seconds(60))
        #expect(pacer.bytes == ChunkPacer.minimumBytes)
    }

    @Test func aSmallMaximumRules() {
        var pacer = ChunkPacer(maximumBytes: 1_000)
        #expect(pacer.bytes == 1_000)
        pacer.record(bytes: 1_000, took: .seconds(60))
        #expect(pacer.bytes == 1_000)
    }
}

/// Audit finding 3: a write to a full ssh pipe used to hold up the heartbeat and
/// `checkNow()`. A `PingChannel` whose writes hang plays the full pipe.
@Suite(.timeLimit(.minutes(1))) struct StalledLinkTests {
    let clock = VirtualClock()
    let resets = CallCounter()
    let timing = Heartbeat(interval: .seconds(2), silenceLimit: .seconds(6), probeTimeout: .milliseconds(1_900))

    private func connection(_ script: LinkScript, sendLimitBytes: Int = HostConnection.defaultSendLimitBytes) -> HostConnection {
        let (clock, resets) = (clock, resets)
        return HostConnection(
            makeChannel: { try await script.make() },
            sleep: { _ in },
            heartbeat: timing,
            tick: { try await clock.sleep($0) },
            now: { clock.now },
            sendLimitBytes: sendLimitBytes,
            resetTransport: { resets.call() }
        )
    }

    private func waitUntil(_ condition: () async -> Bool) async {
        while await !condition(), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    private func connected(_ connection: HostConnection, _ channel: PingChannel) async -> AsyncStream<ConnectionState>.Iterator {
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .connected])
        await waitUntil { channel.pings.count == 1 && clock.waiting(for: timing.interval) == 1 }
        return states
    }

    @Test func aStalledWriteHoldsUpNeitherSendingNorReceiving() async throws {
        let channel = PingChannel()
        let connection = connection(LinkScript([channel]))
        var messages = connection.messages.makeAsyncIterator()
        _ = await connected(connection, channel)
        channel.stallWrites()

        // Sends return at once, although nothing is taken.
        let start = ContinuousClock.now
        for index in 1...50 { try await connection.send(.sendText(sessionId: "s", text: "t\(index)")) }
        #expect(ContinuousClock.now - start < .milliseconds(500))
        await waitUntil { channel.stalledWrites == 1 }
        // Incoming lines are still delivered.
        channel.serve(.projects([]))
        #expect(await messages.next(2) == [PingChannel.snapshot, .projects([])])
        #expect(channel.sent.count == 2)

        // When the pipe drains everything goes out, in the order sent.
        channel.releaseWrites()
        await waitUntil { channel.sent.count == 52 }
        let texts = channel.sent.compactMap { if case .sendText(_, let text, _, _, _, _) = $0 { text } else { nil } }
        #expect(texts == (1...50).map { "t\($0)" })
        await connection.stop()
    }

    @Test func aCheckFindsALinkDeadBehindAStalledWrite() async throws {
        let first = PingChannel()
        let second = PingChannel()
        let connection = connection(LinkScript([first, second]))
        var states = await connected(connection, first)
        // The first ping's pong is read: it cannot arrive late and answer the probe.
        await waitUntil { await connection.pinger.linesHeard == 2 }
        first.stallWrites()
        first.set(pongs: .ignore)
        try await connection.send(.interrupt(sessionId: "s"))
        await waitUntil { first.stalledWrites == 1 }

        await connection.checkNow()
        await waitUntil { clock.waiting(for: timing.probeTimeout) == 1 }
        clock.advance(timing.probeTimeout)
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(first.isClosed)
        #expect(resets.value == 1)
        // Nothing queued for the dead link leaks into the new one.
        await waitUntil { second.pings.count == 1 }
        #expect(second.sent.count == 2)
        await connection.stop()
    }

    @Test func theHeartbeatFindsALinkDeadBehindAStalledWrite() async throws {
        let first = PingChannel()
        let second = PingChannel()
        let connection = connection(LinkScript([first, second]))
        var states = await connected(connection, first)
        first.stallWrites()
        while !first.isClosed {
            clock.advance(timing.interval)
            await waitUntil { first.isClosed || clock.waiting(for: timing.interval) == 1 }
        }
        #expect(clock.elapsed <= .seconds(8))
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        await connection.stop()
    }

    @Test func pastTheLimitASendIsRefusedButAPingStillQueues() async throws {
        let channel = PingChannel()
        let connection = connection(LinkScript([channel]), sendLimitBytes: 2_000)
        _ = await connected(connection, channel)
        channel.stallWrites()
        let text = String(repeating: "x", count: 900)
        try await connection.send(.sendText(sessionId: "s", text: text))
        await waitUntil { channel.stalledWrites == 1 }
        try await connection.send(.sendText(sessionId: "s", text: text))
        try await connection.send(.sendText(sessionId: "s", text: text))
        await #expect(throws: ConnectionError.backpressure) {
            try await connection.send(.sendText(sessionId: "s", text: text))
        }
        await connection.checkNow()
        channel.releaseWrites()
        await waitUntil { channel.sent.count == 6 }
        // The ping queued last was written before the texts still waiting.
        let kinds = channel.sent.map { if case .ping = $0 { "ping" } else { "other" } }
        #expect(kinds == ["other", "ping", "other", "ping", "other", "other"])
        await connection.stop()
    }

    @Test func anUploadYieldsToADecision() async throws {
        let channel = PingChannel()
        let connection = connection(LinkScript([channel]))
        _ = await connected(connection, channel)
        channel.stallWrites()
        let upload = UUID()
        let decision = ClientMessage.decide(id: UUID(), verdict: .allow, message: nil)
        try await connection.send(.listAgents)
        await waitUntil { channel.stalledWrites == 1 }
        for index in 0..<3 { try await connection.send(.attachmentChunk(uploadId: upload, index: index, data: Data(count: 8))) }
        try await connection.send(decision)
        channel.releaseWrites()
        await waitUntil { channel.sent.count == 7 }
        #expect(channel.sent[3] == decision)
        #expect(channel.sent.last == .attachmentChunk(uploadId: upload, index: 2, data: Data(count: 8)))
        await connection.stop()
    }

    /// A write still hanging when the host ends the link fails once the link is closed; the
    /// link is over by then, so that failure closes nothing again and resets nothing.
    @Test func aWriteThatFailsAfterTheLinkEndedChangesNothing() async throws {
        let channel = PingChannel()
        let script = LinkScript([channel])
        let connection = connection(script)
        var states = await connected(connection, channel)
        channel.stallWrites()
        try await connection.send(.interrupt(sessionId: "s"))
        await waitUntil { channel.stalledWrites == 1 }
        channel.hangUp()
        #expect(await states.next() == .reconnecting(attempt: 1))
        await waitUntil {
            let calls = await script.calls
            return channel.stalledWrites == 0 && calls == 2
        }
        await connection.stop()
        #expect(channel.closes == 1)
        #expect(resets.value == 0)
    }

    @Test func aChannelThatRefusesHelloIsNotADeadLinkAndBacksOff() async throws {
        let refusing = FakeChannel(write: .fail)
        let channel = PingChannel()
        let connection = connection(LinkScript([refusing, channel]))
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(3) == [.connecting, .reconnecting(attempt: 1), .connected])
        #expect(refusing.isClosed)
        #expect(resets.value == 0)
        await connection.stop()
    }
}

/// The real descriptor core on real pipes: a peer that reads nothing.
@Suite(.timeLimit(.minutes(1))) struct DescriptorChannelWriteTests {
    private func pipePair() -> (read: Int32, write: Int32) {
        var fds: [Int32] = [-1, -1]
        _ = pipe(&fds)
        return (fds[0], fds[1])
    }

    @Test func aWriteToAFullPipeWaitsOffThePoolAndEndsWhenTheChannelCloses() async throws {
        let incoming = pipePair()
        let outgoing = pipePair()
        let channel = DescriptorChannel(
            readFD: incoming.read, writeFD: outgoing.write,
            interrupt: {
                // What ending ssh does: both pipes lose their far end.
                _ = Darwin.close(incoming.write)
                _ = Darwin.close(outgoing.read)
            },
            release: {
                _ = Darwin.close(incoming.read)
                _ = Darwin.close(outgoing.write)
            })
        let lines = channel.lines()
        // 2 MiB into a pipe nobody reads: far more than the pipe holds.
        let writing = Task { try await channel.write(Data(count: 2 * 1024 * 1024)) }
        try await Task.sleep(for: .milliseconds(100))
        let queued = Task { try await channel.write(Data("after\n".utf8)) }
        try await Task.sleep(for: .milliseconds(50))

        // Reading still works while the write is stuck.
        _ = "hello\n".withCString { Darwin.write(incoming.write, $0, 6) }
        var iterator = lines.makeAsyncIterator()
        #expect(try await iterator.next() == Data("hello".utf8))

        channel.close()
        await #expect(throws: ChannelError.system(EPIPE)) { try await writing.value }
        await #expect(throws: ChannelError.system(EPIPE)) { try await queued.value }
        await #expect(throws: ChannelError.closed) { try await channel.write(Data("late\n".utf8)) }
    }

    @Test func writesArriveInFullAndInOrder() async throws {
        let incoming = pipePair()
        let outgoing = pipePair()
        let channel = DescriptorChannel(
            readFD: incoming.read, writeFD: outgoing.write, interrupt: { _ = Darwin.close(incoming.write) },
            release: {
                _ = Darwin.close(incoming.read)
                _ = Darwin.close(outgoing.write)
            })
        try await channel.write(Data("one\n".utf8))
        try await channel.write(Data("two\n".utf8))
        var buffer = [UInt8](repeating: 0, count: 16)
        let count = read(outgoing.read, &buffer, 16)
        #expect(String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self) == "one\ntwo\n")
        _ = Darwin.close(outgoing.read)
        channel.close()
    }
}

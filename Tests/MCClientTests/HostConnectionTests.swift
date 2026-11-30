import Foundation
import MCProtocol
import Testing
@testable import MCClient

@Suite(.timeLimit(.minutes(1))) struct HostConnectionTests {
    private func event(_ seq: Int64) -> ServerMessage {
        .event(seq: seq, .sessionRemoved(id: "s\(seq)"))
    }

    private func snapshot(_ seq: Int64) -> ServerMessage {
        .event(seq: seq, .snapshot(sessions: [], pending: []))
    }

    private func connection(
        _ script: ChannelScript,
        sleeper: SleepRecorder = SleepRecorder()
    ) -> HostConnection {
        HostConnection(makeChannel: { try await script.make() }, sleep: { try await sleeper.sleep($0) })
    }

    /// Polls until `condition` holds (the test's time limit bounds a failure).
    private func waitUntil(_ condition: () async throws -> Bool) async rethrows {
        while try await !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func helloCursorIsNilOnFirstConnect() async throws {
        let channel = FakeChannel()
        let connection = connection(ChannelScript([.channel(channel)]))
        var states = connection.states.makeAsyncIterator()
        await connection.start()

        #expect(await states.next(2) == [.connecting, .connected])
        #expect(try channel.sent == [.hello(cursor: nil, features: ClientFeature.announced)])
        #expect(await connection.lastSeq == nil)
        await connection.stop()
    }

    /// N2: a long line in pieces is delivered once whole; a broken piece ends the connection,
    /// so a line with a piece missing is never acted on.
    @Test func piecesAreJoinedAndABrokenOneEndsTheLink() async throws {
        let first = FakeChannel()
        let second = FakeChannel()
        let connection = connection(ChannelScript([.channel(first), .channel(second)]))
        var states = connection.states.makeAsyncIterator()
        var messages = connection.messages.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .connected])
        let long = ServerMessage.error(String(repeating: "é\"", count: 20_000))
        let parts = try #require(LineParts.split(try LineCodec.encode(long), id: UUID()))
        for part in parts { try first.serve(part) }
        #expect(await messages.next(2) == [FakeChannel.greeting, long])
        try first.serve(.linePart(id: UUID(), index: 3, last: true, text: "x"))
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        await connection.stop()
    }

    @Test func reconnectsAfterADropWithTheLastSeq() async throws {
        let first = FakeChannel()
        let second = FakeChannel()
        let sleeper = SleepRecorder()
        let connection = connection(ChannelScript([.channel(first), .channel(second)]), sleeper: sleeper)
        var states = connection.states.makeAsyncIterator()
        var messages = connection.messages.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .connected])

        try first.serve(event(5))
        try first.serve(event(6))
        #expect(await messages.next(3) == [FakeChannel.greeting, event(5), event(6)])
        #expect(await connection.lastSeq == 6)

        first.drop()
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(first.isClosed)
        #expect(try second.sent == [.hello(cursor: 6, features: ClientFeature.announced)])
        #expect(sleeper.recorded == [.milliseconds(250)])
        await connection.stop()
    }

    @Test func dropsDuplicateAndOldSeqs() async throws {
        let channel = FakeChannel()
        let connection = connection(ChannelScript([.channel(channel)]))
        var states = connection.states.makeAsyncIterator()
        var messages = connection.messages.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .connected])

        for message in [event(1), event(2), event(2), event(1), .projects([]), event(3)] {
            try channel.serve(message)
        }
        #expect(await messages.next(5) == [FakeChannel.greeting, event(1), event(2), .projects([]), event(3)])
        #expect(await connection.lastSeq == 3)
        await connection.stop()
    }

    @Test func snapshotsAreAlwaysDeliveredAndResetTheSeq() async throws {
        let channel = FakeChannel()
        let connection = connection(ChannelScript([.channel(channel)]))
        var states = connection.states.makeAsyncIterator()
        var messages = connection.messages.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .connected])

        // A restarted host starts over below the client's seq; equal seqs also count.
        for message in [event(10), snapshot(10), snapshot(3), event(4), event(5)] {
            try channel.serve(message)
        }
        #expect(await messages.next(6) == [
            FakeChannel.greeting, event(10), snapshot(10), snapshot(3), event(4), event(5),
        ])
        #expect(await connection.lastSeq == 5)
        await connection.stop()
    }

    /// Usage is host state: a new subscription repeats it at the snapshot's seq, and it
    /// is delivered even then; it never moves the seq back.
    @Test func usageIsAlwaysDelivered() async throws {
        let channel = FakeChannel()
        let connection = connection(ChannelScript([.channel(channel)]))
        var states = connection.states.makeAsyncIterator()
        var messages = connection.messages.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .connected])

        let usage = ServerMessage.event(seq: 4, .usage(SubscriptionUsage(
            fiveHourPercent: 1, fiveHourResetsAt: nil, sevenDayPercent: nil, sevenDayResetsAt: nil,
            observedAt: Date(timeIntervalSince1970: 0))))
        let later = ServerMessage.event(seq: 9, .usage(SubscriptionUsage(
            fiveHourPercent: 2, fiveHourResetsAt: nil, sevenDayPercent: nil, sevenDayResetsAt: nil,
            observedAt: Date(timeIntervalSince1970: 0))))
        for message in [usage, snapshot(4), usage, event(5), usage, later, event(9), event(10)] {
            try channel.serve(message)
        }
        #expect(await messages.next(8) == [
            FakeChannel.greeting, usage, snapshot(4), usage, event(5), usage, later, event(10),
        ])
        #expect(await connection.lastSeq == 10)
        await connection.stop()
    }

    @Test func backsOffBetweenFailuresAndResetsAfterTheHostSpeaks() async throws {
        let first = FakeChannel()
        let second = FakeChannel()
        let sleeper = SleepRecorder()
        let script = ChannelScript([.failure, .failure, .failure, .channel(first), .channel(second)])
        let connection = connection(script, sleeper: sleeper)
        var states = connection.states.makeAsyncIterator()
        await connection.start()

        #expect(await states.next(5) == [
            .connecting, .reconnecting(attempt: 1), .reconnecting(attempt: 2), .reconnecting(attempt: 3), .connected,
        ])
        first.drop()
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(sleeper.recorded == [.milliseconds(250), .milliseconds(500), .seconds(1), .milliseconds(250)])
        await connection.stop()
    }

    /// Review round 2, N2: a link the host ended with an error is a failed attempt. If it
    /// counted as a success the client would reconnect a quarter second later, for ever.
    /// An error as the host's last word, plain (older host) or structured (OLD3).
    static func lastWord(_ text: String, structured: Bool) -> ServerMessage {
        structured ? .failure(HostError(.busy, message: text)) : .error(text)
    }

    @Test(arguments: [false, true])
    func aLinkTheHostEndedWithAnErrorKeepsTheBackoffGrowing(structured: Bool) async throws {
        let sleeper = SleepRecorder()
        let refused = (0..<3).map { _ in FakeChannel() }
        let fine = FakeChannel()
        let connection = connection(ChannelScript(refused.map { .channel($0) } + [.channel(fine)]), sleeper: sleeper)
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next() == .connecting)
        for (attempt, channel) in refused.enumerated() {
            #expect(await states.next() == .connected)
            try channel.serve(Self.lastWord("too many requests", structured: structured))
            channel.drop()
            #expect(await states.next() == .reconnecting(attempt: attempt + 1))
        }
        #expect(await states.next() == .connected)
        #expect(sleeper.recorded == [.milliseconds(250), .milliseconds(500), .seconds(1)])
        // A link that ends after anything else starts the backoff over.
        try fine.serve(Self.lastWord("only a reply", structured: structured))
        try fine.serve(.projects([]))
        fine.drop()
        #expect(await states.next() == .reconnecting(attempt: 1))
        await connection.stop()
    }

    /// Review round 3, M4: a pong after an error shows the host did not end the link with
    /// that error. The drop that follows is an ordinary one and the backoff starts over.
    @Test(arguments: [false, true])
    func aPongAfterAnErrorMeansTheHostDidNotEndTheLink(structured: Bool) async throws {
        let sleeper = SleepRecorder()
        let channels = (0..<3).map { _ in FakeChannel() }
        let connection = connection(ChannelScript(channels.map { .channel($0) }), sleeper: sleeper)
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next() == .connecting)
        for channel in channels.prefix(2) {
            #expect(await states.next() == .connected)
            try channel.serve(Self.lastWord("only a reply", structured: structured))
            try channel.serve(.pong(nonce: 7))
            channel.drop()
            #expect(await states.next() == .reconnecting(attempt: 1))
        }
        #expect(await states.next() == .connected)
        #expect(sleeper.recorded == [.milliseconds(250), .milliseconds(250)])
        await connection.stop()
    }

    @Test func hangUpAfterHelloIsNotAConnectionAndBacksOff() async throws {
        let sleeper = SleepRecorder()
        let hangUps = (0..<3).map { _ in ChannelScript.Step.channel(FakeChannel(afterHello: .hangUp)) }
        let connection = connection(ChannelScript(hangUps), sleeper: sleeper)
        var states = connection.states.makeAsyncIterator()
        await connection.start()

        #expect(await states.next(4) == [
            .connecting, .reconnecting(attempt: 1), .reconnecting(attempt: 2), .reconnecting(attempt: 3),
        ])
        // Each backoff sleep starts just after its state is announced.
        await waitUntil { sleeper.recorded.count == 3 }
        #expect(sleeper.recorded == [.milliseconds(250), .milliseconds(500), .seconds(1)])
        await connection.stop()
    }

    @Test func sendRequiresTheHostToHaveSpoken() async throws {
        let channel = FakeChannel(afterHello: .silent)
        let connection = connection(ChannelScript([.channel(channel)]))
        await #expect(throws: ConnectionError.notConnected) { try await connection.send(.listProjects) }

        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next() == .connecting)
        try await waitUntil { try channel.sent == [.hello(cursor: nil, features: ClientFeature.announced)] }
        await #expect(throws: ConnectionError.notConnected) { try await connection.send(.listProjects) }

        try channel.serve(.projects([]))
        #expect(await states.next() == .connected)
        try await connection.send(.listProjects)
        // Sent means queued: the writer task delivers it.
        try await waitUntil { try channel.sent == [.hello(cursor: nil, features: ClientFeature.announced), .listProjects] }

        await connection.stop()
        await #expect(throws: ConnectionError.notConnected) { try await connection.send(.listProjects) }
    }

    @Test func invalidFirstLineIsNotAConnection() async throws {
        let first = FakeChannel(afterHello: .silent)
        let second = FakeChannel()
        let connection = connection(ChannelScript([.channel(first), .channel(second)]))
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next() == .connecting)
        try await waitUntil { try !first.sent.isEmpty }

        first.serveRaw(Data("not json".utf8))
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(first.isClosed)
        await connection.stop()
    }

    @Test func invalidLineDropsTheConnection() async throws {
        let first = FakeChannel()
        let second = FakeChannel()
        let connection = connection(ChannelScript([.channel(first), .channel(second)]))
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .connected])

        first.serveRaw(Data("not json".utf8))
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(first.isClosed)
        await connection.stop()
    }

    @Test func failedHelloCountsAsAFailedAttempt() async throws {
        let broken = FakeChannel(write: .fail)
        let working = FakeChannel()
        let connection = connection(ChannelScript([.channel(broken), .channel(working)]))
        var states = connection.states.makeAsyncIterator()
        await connection.start()

        #expect(await states.next(3) == [.connecting, .reconnecting(attempt: 1), .connected])
        #expect(broken.isClosed)
        await connection.stop()
    }

    @Test func recordsTheEndedChannelsDiagnostics() async throws {
        let first = FakeChannel(afterHello: .hangUp, diagnostics: "Permission denied (publickey).")
        let second = FakeChannel(afterHello: .hangUp)
        let connection = connection(ChannelScript([.channel(first), .channel(second)]))
        var states = connection.states.makeAsyncIterator()
        #expect(await connection.lastChannelError == nil)
        await connection.start()

        #expect(await states.next(2) == [.connecting, .reconnecting(attempt: 1)])
        #expect(await connection.lastChannelError == "Permission denied (publickey).")
        // A later channel without diagnostics keeps the last known error.
        #expect(await states.next() == .reconnecting(attempt: 2))
        #expect(await connection.lastChannelError == "Permission denied (publickey).")
        await connection.stop()
    }

    @Test func statesKeepOnlyTheNewest16() async throws {
        let script = ChannelScript(Array(repeating: .failure, count: 20))
        let connection = connection(script)
        await connection.start()
        await waitUntil { await script.calls == 21 }

        var states = connection.states.makeAsyncIterator()
        #expect(await states.next(16) == (5...20).map { .reconnecting(attempt: $0) })
        await connection.stop()
    }

    @Test func stopWhileConnectedClosesTheChannelAndEndsStreams() async throws {
        let channel = FakeChannel()
        let script = ChannelScript([.channel(channel)])
        let connection = connection(script)
        var states = connection.states.makeAsyncIterator()
        var messages = connection.messages.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .connected])

        await connection.stop()
        #expect(channel.isClosed)
        #expect(await states.next() == nil)
        #expect(await messages.next() == FakeChannel.greeting)
        #expect(await messages.next() == nil)
        #expect(await script.calls == 1)
    }

    @Test func stopWhileWaitingForTheHostClosesTheChannel() async throws {
        let channel = FakeChannel(afterHello: .silent)
        let connection = connection(ChannelScript([.channel(channel)]))
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next() == .connecting)
        try await waitUntil { try !channel.sent.isEmpty }

        await connection.stop()
        #expect(channel.isClosed)
        #expect(await states.next() == nil)
    }

    @Test func stopInterruptsABackoffSleep() async throws {
        let connection = HostConnection(
            makeChannel: { throw FakeError() },
            sleep: { try await Task.sleep(for: $0 * 3600) }
        )
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .reconnecting(attempt: 1)])

        await connection.stop()
        #expect(await states.next() == nil)
    }

    @Test func stopEndsRetriesEvenIfTheSleepIgnoresCancellation() async throws {
        let script = ChannelScript([.failure])
        let connection = HostConnection(
            makeChannel: { try await script.make() },
            sleep: { try? await Task.sleep(for: $0 * 3600) }
        )
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .reconnecting(attempt: 1)])

        await connection.stop()
        #expect(await states.next() == nil)
        #expect(await script.calls == 1)
    }

    @Test func stopDuringHelloClosesTheNewChannel() async throws {
        let channel = FakeChannel(write: .waitForCancellation)
        let connection = connection(ChannelScript([.channel(channel)]))
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next() == .connecting)

        await connection.stop()
        #expect(channel.isClosed)
        #expect(await states.next() == nil)
    }

    @Test func channelOpenedAfterStopIsClosedUnused() async throws {
        let channel = FakeChannel()
        let connection = HostConnection(makeChannel: {
            try? await Task.sleep(for: .seconds(3600))
            return channel
        })
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next() == .connecting)

        await connection.stop()
        #expect(channel.isClosed)
        #expect(try channel.sent.isEmpty)
        #expect(await states.next() == nil)
    }

    @Test func stopWhileOpeningAChannel() async throws {
        let script = ChannelScript([])
        let connection = connection(script)
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next() == .connecting)

        await connection.stop()
        #expect(await states.next() == nil)
    }

    @Test func startIsIdempotentAndIgnoredAfterStop() async throws {
        let script = ChannelScript([.channel(FakeChannel())])
        let connection = connection(script)
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .connected])
        #expect(await script.calls == 1)

        await connection.stop()
        await connection.start()
        #expect(await states.next() == nil)
        #expect(await script.calls == 1)
    }

    @Test func stopWithoutStartEndsStreams() async {
        let connection = connection(ChannelScript([]))
        var states = connection.states.makeAsyncIterator()
        await connection.stop()
        #expect(await states.next() == nil)
    }

    @Test func defaultsUseTheDefaultBackoffAndRealSleep() async {
        let connection = HostConnection(makeChannel: { throw FakeError() })
        var states = connection.states.makeAsyncIterator()
        let start = ContinuousClock.now
        await connection.start()
        // The second attempt comes only after the default first delay of a quarter second.
        #expect(await states.next(3) == [.connecting, .reconnecting(attempt: 1), .reconnecting(attempt: 2)])
        #expect(ContinuousClock.now - start >= .milliseconds(250))
        await connection.stop()
    }
}

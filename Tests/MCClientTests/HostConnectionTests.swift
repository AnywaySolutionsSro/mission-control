import Foundation
import MCProtocol
import Testing
@testable import MCClient

@Suite(.timeLimit(.minutes(1))) struct HostConnectionTests {
    private func event(_ seq: Int64) -> ServerMessage {
        .event(seq: seq, .sessionRemoved(id: "s\(seq)"))
    }

    private func connection(
        _ script: ChannelScript,
        sleeper: SleepRecorder = SleepRecorder()
    ) -> HostConnection {
        HostConnection(makeChannel: { try await script.make() }, sleep: { try await sleeper.sleep($0) })
    }

    @Test func helloCursorIsNilOnFirstConnect() async throws {
        let channel = FakeChannel()
        let connection = connection(ChannelScript([.channel(channel)]))
        var states = connection.states.makeAsyncIterator()
        await connection.start()

        #expect(await states.next(2) == [.connecting, .connected])
        #expect(try channel.sent == [.hello(cursor: nil)])
        #expect(await connection.lastSeq == nil)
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
        #expect(await messages.next(2) == [event(5), event(6)])
        #expect(await connection.lastSeq == 6)

        first.drop()
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(first.isClosed)
        #expect(try second.sent == [.hello(cursor: 6)])
        #expect(sleeper.recorded == [.seconds(1)])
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
        #expect(await messages.next(4) == [event(1), event(2), .projects([]), event(3)])
        #expect(await connection.lastSeq == 3)
        await connection.stop()
    }

    @Test func backsOffBetweenFailuresAndResetsAfterConnecting() async throws {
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
        #expect(sleeper.recorded == [.seconds(1), .seconds(2), .seconds(4), .seconds(1)])
        await connection.stop()
    }

    @Test func sendRequiresAConnection() async throws {
        let channel = FakeChannel()
        let connection = connection(ChannelScript([.channel(channel)]))
        await #expect(throws: ConnectionError.notConnected) { try await connection.send(.listProjects) }

        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .connected])
        try await connection.send(.listProjects)
        #expect(try channel.sent == [.hello(cursor: nil), .listProjects])

        await connection.stop()
        await #expect(throws: ConnectionError.notConnected) { try await connection.send(.listProjects) }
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
        #expect(await messages.next() == nil)
        #expect(await script.calls == 1)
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
        // The second attempt comes only after the default first delay of one second.
        #expect(await states.next(3) == [.connecting, .reconnecting(attempt: 1), .reconnecting(attempt: 2)])
        #expect(ContinuousClock.now - start >= .seconds(1))
        await connection.stop()
    }
}

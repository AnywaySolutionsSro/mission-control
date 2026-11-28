import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCClient

/// Hands out channels in order (nil = a failed attempt), then hangs until cancelled.
actor LinkScript {
    private var steps: [(any ByteChannel)?]
    private(set) var calls = 0

    init(_ steps: [(any ByteChannel)?]) {
        self.steps = steps
    }

    func make() async throws -> any ByteChannel {
        calls += 1
        guard !steps.isEmpty else {
            try await Task.sleep(for: .seconds(3600))
            throw FakeError()
        }
        guard let channel = steps.removeFirst() else { throw FakeError() }
        return channel
    }
}

@Suite(.timeLimit(.minutes(1))) struct HeartbeatTests {
    let ticker = ManualTicker()
    let sleeper = SleepRecorder()
    let resets = CallCounter()

    private func connection(
        _ script: LinkScript,
        sleep: HostConnection.Sleep? = nil
    ) -> HostConnection {
        let (ticker, sleeper, resets) = (ticker, sleeper, resets)
        return HostConnection(
            makeChannel: { try await script.make() },
            sleep: sleep ?? { try await sleeper.sleep($0) },
            tick: { try await ticker.sleep($0) },
            resetTransport: { resets.call() }
        )
    }

    private func waitUntil(_ condition: () async -> Bool) async {
        while await !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Connects and waits until the heartbeat sleeps.
    private func connected(_ connection: HostConnection) async -> AsyncStream<ConnectionState>.Iterator {
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .connected])
        return states
    }

    @Test func answeredPingsReportTheRoundTripAndStayOffTheMessages() async throws {
        let channel = PingChannel()
        let connection = connection(LinkScript([channel]))
        var latencies = connection.latencies.makeAsyncIterator()
        var messages = connection.messages.makeAsyncIterator()
        _ = await connected(connection)
        await waitUntil { ticker.waiting(for: .seconds(15)) == 1 }

        ticker.fire()
        let latency = try #require(await latencies.next())
        #expect(try #require(latency) >= .zero)
        #expect(channel.pings == [1])
        channel.serve(.projects([]))
        #expect(await messages.next(2) == [PingChannel.snapshot, .projects([])])
        await connection.stop()
        #expect(await latencies.next() == .some(nil))
    }

    @Test func twoMissedPongsDeclareTheLinkDeadAndReconnectAtOnce() async throws {
        let first = PingChannel(pongs: .ignore)
        let second = PingChannel()
        let connection = connection(LinkScript([first, second]))
        var latencies = connection.latencies.makeAsyncIterator()
        var states = await connected(connection)

        for count in 1...2 {
            await waitUntil { ticker.waiting(for: .seconds(15)) == 1 }
            ticker.fire()
            await waitUntil { first.pings.count == count }
        }
        await waitUntil { ticker.waiting(for: .seconds(15)) == 1 }
        ticker.fire()

        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(first.isClosed)
        #expect(first.pings == [1, 2])
        #expect(resets.value == 1)
        #expect(sleeper.recorded.isEmpty)
        #expect(second.sent.first == .hello(cursor: 1))
        #expect(await latencies.next() == .some(nil))
        await connection.stop()
    }

    @Test func aLatePongProvesLifeButMeasuresNothing() async throws {
        let channel = PingChannel(pongs: .ignore)
        let connection = connection(LinkScript([channel]))
        var latencies = connection.latencies.makeAsyncIterator()
        _ = await connected(connection)
        for count in 1...2 {
            await waitUntil { ticker.waiting(for: .seconds(15)) == 1 }
            ticker.fire()
            await waitUntil { channel.pings.count == count }
        }
        // The answer to ping 1 arrives after ping 2 went out: alive, but no round trip.
        channel.serve(.pong(nonce: 1))
        // The next beat must find it counted, or it would be the second miss and end the link.
        await waitUntil { await connection.pinger.missed == 0 }
        await waitUntil { ticker.waiting(for: .seconds(15)) == 1 }
        ticker.fire()
        await waitUntil { channel.pings.count == 3 }
        #expect(!channel.isClosed)

        channel.serve(.pong(nonce: 3))
        let latency = try #require(await latencies.next())
        #expect(latency != nil)
        await connection.stop()
    }

    @Test func anOlderHostIsNeverPingedAndACheckReopensTheLink() async throws {
        let first = PingChannel(olderHost: true)
        let second = PingChannel(olderHost: true)
        let script = LinkScript([first, second])
        let connection = connection(script)
        var states = await connected(connection)
        try await Task.sleep(for: .milliseconds(20))
        #expect(ticker.waiting == 0)

        await connection.checkNow()
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(first.isClosed)
        #expect(first.pings.isEmpty)
        #expect(resets.value == 1)
        #expect(sleeper.recorded.isEmpty)
        await connection.stop()
    }

    @Test func anAnsweredProbeKeepsTheLink() async throws {
        let channel = PingChannel()
        let script = LinkScript([channel])
        let connection = connection(script)
        var latencies = connection.latencies.makeAsyncIterator()
        _ = await connected(connection)
        await waitUntil { ticker.waiting(for: .seconds(15)) == 1 }

        await connection.checkNow()
        #expect(try #require(await latencies.next()) != nil)
        await waitUntil { ticker.waiting(for: .seconds(3)) == 1 }
        ticker.fire(.seconds(3))
        try await Task.sleep(for: .milliseconds(20))
        #expect(!channel.isClosed)
        #expect(await script.calls == 1)
        #expect(resets.value == 0)
        await connection.stop()
    }

    @Test func anUnansweredProbeDeclaresTheLinkDead() async throws {
        let first = PingChannel(pongs: .ignore)
        let second = PingChannel()
        let connection = connection(LinkScript([first, second]))
        var states = await connected(connection)
        await waitUntil { ticker.waiting(for: .seconds(15)) == 1 }

        await connection.checkNow()
        #expect(first.pings == [1])
        // A second check replaces the first probe: only its timeout counts.
        await connection.checkNow()
        #expect(first.pings == [1, 2])
        await waitUntil { ticker.waiting(for: .seconds(3)) == 1 }
        ticker.fire(.seconds(3))

        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(first.isClosed)
        #expect(resets.value == 1)
        #expect(sleeper.recorded.isEmpty)
        await connection.stop()
    }

    @Test func aProbeAnsweredByAnOlderLinkIsIgnored() async throws {
        let first = PingChannel(pongs: .ignore)
        let second = PingChannel(pongs: .ignore)
        let connection = connection(LinkScript([first, second]))
        var states = await connected(connection)
        await waitUntil { ticker.waiting(for: .seconds(15)) == 1 }
        await connection.checkNow()
        await waitUntil { ticker.waiting(for: .seconds(3)) == 1 }

        // The link drops on its own before the probe times out; the new one is not judged by it.
        await first.close()
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        ticker.fire(.seconds(3))
        try await Task.sleep(for: .milliseconds(20))
        #expect(!second.isClosed)
        await connection.stop()
    }

    @Test func aFailedPingWriteMeansTheLinkIsDead() async throws {
        let first = PingChannel()
        let second = PingChannel()
        let connection = connection(LinkScript([first, second]))
        var states = await connected(connection)
        await waitUntil { ticker.waiting(for: .seconds(15)) == 1 }

        first.failWrites()
        ticker.fire()
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(resets.value == 1)
        await connection.stop()
    }

    @Test func aProbeThatCannotBeSentClosesTheLink() async throws {
        let first = PingChannel()
        let second = PingChannel()
        let connection = connection(LinkScript([first, second]))
        var states = await connected(connection)
        await waitUntil { ticker.waiting(for: .seconds(15)) == 1 }

        first.failWrites()
        await connection.checkNow()
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(ticker.waiting(for: .seconds(3)) == 0)
        await connection.stop()
    }

    @Test func checkNowCutsTheBackoffShort() async throws {
        let channel = PingChannel()
        let connection = connection(LinkScript([nil, channel]), sleep: { try await Task.sleep(for: $0 * 3600) })
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .reconnecting(attempt: 1)])

        await connection.checkNow()
        #expect(await states.next() == .connected)
        #expect(resets.value == 1)
        await connection.stop()
    }

    @Test func checkNowWhileWaitingForTheHostStartsOver() async throws {
        let silent = FakeChannel(afterHello: .silent)
        let channel = PingChannel()
        let connection = connection(LinkScript([silent, channel]))
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next() == .connecting)
        await waitUntil { (try? silent.sent.isEmpty) == false }

        await connection.checkNow()
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(silent.isClosed)
        #expect(resets.value == 1)
        #expect(sleeper.recorded.isEmpty)
        await connection.stop()
    }

    @Test func checkNowBeforeStartOrAfterStopDoesNothing() async throws {
        let script = LinkScript([PingChannel()])
        let connection = connection(script)
        await connection.checkNow()
        #expect(await script.calls == 0)
        _ = await connected(connection)
        await connection.stop()
        await connection.checkNow()
        #expect(await script.calls == 1)
        #expect(resets.value == 0)
    }

    @Test func aNewerHostsUnknownMessagesAreSkipped() async throws {
        let channel = PingChannel()
        let connection = connection(LinkScript([channel]))
        var messages = connection.messages.makeAsyncIterator()
        _ = await connected(connection)
        channel.serveRaw(#"{"teleport":{"to":"mars"}}"#)
        channel.serve(.projects([]))
        #expect(await messages.next(2) == [PingChannel.snapshot, .projects([])])
        #expect(!channel.isClosed)
        await connection.stop()
    }

    @Test func theDefaultsAndLimits() {
        #expect(Heartbeat.default == Heartbeat(interval: .seconds(15), missedLimit: 2, probeTimeout: .seconds(3)))
        #expect(Heartbeat(interval: .seconds(1), missedLimit: 0, probeTimeout: .seconds(1)).missedLimit == 1)
    }

    @Test func thePingerCountsMissesAndMeasuresTheNewestPing() {
        var pinger = Pinger()
        let start = ContinuousClock.now
        let quietBeat = pinger.beat(limit: 2)
        #expect(quietBeat)
        let first = pinger.send(at: start)
        #expect(pinger.isOutstanding(first))
        let missedOnce = pinger.beat(limit: 2)
        #expect(missedOnce)
        #expect(pinger.missed == 1)
        let second = pinger.send(at: start)
        #expect(!pinger.isOutstanding(first))
        let late = pinger.answer(first, at: start + .seconds(1))
        #expect(late == nil)
        #expect(pinger.missed == 0)
        let roundTrip = pinger.answer(second, at: start + .milliseconds(40))
        #expect(roundTrip == .milliseconds(40))
        #expect(pinger.outstanding == nil)
        _ = pinger.send(at: start)
        let alive = pinger.beat(limit: 1)
        #expect(!alive)
    }
}

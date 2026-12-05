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

/// Liveness on a virtual clock: how fast a dead link is found, what counts as proof of
/// life, and what a check after wake or a network change does.
@Suite(.timeLimit(.minutes(1))) struct HeartbeatTests {
    let clock = VirtualClock()
    let sleeper = SleepRecorder()
    let resets = CallCounter()
    /// The defaults, with a probe timeout the tests can tell from the interval.
    let timing: Heartbeat = Heartbeat(
        interval: Heartbeat.default.interval, silenceLimit: Heartbeat.default.silenceLimit,
        probeTimeout: .milliseconds(1_900), helloTimeout: Heartbeat.default.helloTimeout)
    var beat: Duration { timing.interval }

    private func connection(_ script: LinkScript, sleep: HostConnection.Sleep? = nil) -> HostConnection {
        let (clock, sleeper, resets) = (clock, sleeper, resets)
        return HostConnection(
            makeChannel: { try await script.make() },
            sleep: sleep ?? { try await sleeper.sleep($0) },
            heartbeat: timing,
            tick: { try await clock.sleep($0) },
            now: { clock.now },
            resetTransport: { resets.call() }
        )
    }

    /// Polls until `condition` holds; gives up when the test is cancelled (its time limit).
    private func waitUntil(_ condition: () async -> Bool) async {
        while await !condition(), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    /// Connects and waits until the heartbeat sleeps. The first ping may not be written yet,
    /// nor its pong read: a test that needs it settled waits for `linesHeard == 2`.
    private func connected(_ connection: HostConnection) async -> AsyncStream<ConnectionState>.Iterator {
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .connected])
        await waitUntil { clock.waiting(for: beat) == 1 }
        return states
    }

    /// Lets one heartbeat interval pass and waits until the heartbeat sleeps again (or ended).
    private func passOneBeat(until done: () async -> Bool = { false }) async {
        clock.advance(beat)
        await waitUntil { await done() || clock.waiting(for: beat) == 1 }
    }

    @Test func theFirstPingGoesOutAtOnceAndAcknowledgesTheSnapshot() async throws {
        let channel = PingChannel()
        let connection = connection(LinkScript([channel]))
        var latencies = connection.latencies.makeAsyncIterator()
        var messages = connection.messages.makeAsyncIterator()
        _ = await connected(connection)

        let latency = try #require(await latencies.next())
        #expect(latency == .zero)
        #expect(channel.acknowledged == [channel.greetingBytes])
        channel.serve(.projects([]))
        #expect(await messages.next(2) == [PingChannel.snapshot, .projects([])])
        await connection.stop()
        #expect(await latencies.next() == .some(nil))
    }

    @Test func aPingEveryIntervalReportsTheRoundTrip() async throws {
        let channel = PingChannel()
        let connection = connection(LinkScript([channel]))
        var latencies = connection.latencies.makeAsyncIterator()
        _ = await connected(connection)
        _ = await latencies.next()
        for count in 2...4 {
            await passOneBeat()
            #expect(try #require(await latencies.next()) == .zero)
            #expect(channel.pings.count == count)
        }
        // Every pong is itself received, so each ping acknowledges more.
        #expect(channel.acknowledged == channel.acknowledged.sorted())
        #expect(Set(channel.pings).count == 4)
        await connection.stop()
    }

    /// The budget: a dead link is found in under 10 s, and the next attempt starts at once.
    @Test func aSilentLinkIsDeclaredDeadWithinEightSecondsAndReconnectsAtOnce() async throws {
        let first = PingChannel(pongs: .ignore)
        let second = PingChannel()
        let connection = connection(LinkScript([first, second]))
        var states = await connected(connection)

        while !first.isClosed {
            await passOneBeat { first.isClosed }
        }
        #expect(clock.elapsed <= .seconds(8))
        #expect(clock.elapsed == Heartbeat.default.silenceLimit)
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(resets.value == 1)
        #expect(sleeper.recorded.isEmpty)
        #expect(second.sent.first == .hello(cursor: 1, features: ClientFeature.announced))
        await connection.stop()
    }

    /// Audit finding 1: only a pong used to count, so a slow link full of history was
    /// declared dead. Now a link that delivers anything is alive.
    @Test func anyLineProvesTheLinkAliveForAMinuteWithoutPongs() async throws {
        let channel = PingChannel(pongs: .ignore)
        let script = LinkScript([channel])
        let connection = connection(script)
        _ = await connected(connection)
        for step in 1...30 {
            channel.serve(.timeline(sessionId: "s", items: [], reset: false))
            await waitUntil { await connection.pinger.linesHeard == step + 1 }
            // A ping not yet written is replaced by the next: each one goes out before the next beat.
            await waitUntil { channel.pings.count == step }
            await passOneBeat()
        }
        #expect(clock.elapsed == .seconds(60))
        #expect(!channel.isClosed)
        #expect(await script.calls == 1)
        await waitUntil { channel.pings.count == 31 }
        await connection.stop()
    }

    /// N2 review: on a slow link the step shrinks to a tenth of a second of the link, and
    /// while bytes are owed, a line still arriving included, the client acknowledges them
    /// every `Pinger.ackPoll`; the poll ends once nothing is owed.
    /// Re-review: with an L1-era host (no `HostFeature.adaptiveAck`) the client acknowledges
    /// as before, every 8 KiB and at the heartbeat: no step from the link, no poll, so the
    /// host is not made to send a pong for each. A reconnect to a current host adapts again.
    @Test func anOlderHostGetsOnlyStepAndHeartbeatAcknowledgements() async throws {
        let older = PingChannel(pongs: .ignore, host: .linkAckOnly)
        let current = PingChannel(pongs: .ignore)
        let connection = connection(LinkScript([older, current]))
        _ = await connected(connection)
        await waitUntil { older.pings.count == 1 }
        #expect(await connection.pinger.acknowledges)
        #expect(await !connection.pinger.adapts)
        let line = ServerMessage.error(String(repeating: "x", count: 980))
        for count in 2...4 {
            older.serve(line)
            await waitUntil { await connection.pinger.linesHeard == count }
            clock.advance(.milliseconds(200))
        }
        older.serve(.error(String(repeating: "y", count: LinkAck.minimumAckBytes)))
        await waitUntil { await connection.pinger.linesHeard == 5 }
        #expect(await connection.pinger.step == LinkAck.ackEveryBytes)
        #expect(clock.waiting(for: Pinger.ackPoll) == 0)
        #expect(older.pings.count == 1)
        // The link drops; the next host is current: the client adapts to it.
        older.hangUp()
        await waitUntil { await connection.pinger.adapts }
        #expect(await connection.pinger.acknowledges)
        await connection.stop()
    }

    @Test func owedBytesAreAcknowledgedEveryPollUntilNoneAreOwed() async throws {
        let channel = PingChannel(pongs: .ignore)
        let connection = connection(LinkScript([channel]))
        _ = await connected(connection)
        await waitUntil { channel.pings.count == 1 }
        // About 5 KB/s: three lines of 1 000 bytes, 200 ms apart.
        let line = ServerMessage.error(String(repeating: "x", count: 980))
        for count in 2...4 {
            channel.serve(line)
            await waitUntil { await connection.pinger.linesHeard == count }
            clock.advance(.milliseconds(200))
        }
        // A current host: the client adapts.
        #expect(await connection.pinger.adapts)
        let step = await connection.pinger.step
        #expect(step < LinkAck.ackEveryBytes && step >= LinkAck.minimumAckBytes)
        await waitUntil { clock.waiting(for: Pinger.ackPoll) == 0 }
        let pings = channel.pings.count
        channel.serve(.error(String(repeating: "y", count: LinkAck.minimumAckBytes)))
        await waitUntil { await connection.pinger.linesHeard == 5 }
        #expect(channel.pings.count == pings)
        await waitUntil { clock.waiting(for: Pinger.ackPoll) == 1 }
        clock.advance(Pinger.ackPoll)
        await waitUntil { channel.pings.count == pings + 1 }
        #expect(await connection.pinger.unacknowledged == 0)
        // Nothing owed at the next look: the poll ends, no more pings.
        await waitUntil { clock.waiting(for: Pinger.ackPoll) == 1 }
        clock.advance(Pinger.ackPoll)
        await waitUntil { await connection.ackPollTask == nil }
        #expect(channel.pings.count == pings + 1)
        await connection.stop()
    }

    @Test func aLatePongMeasuresNothing() async throws {
        let channel = PingChannel(pongs: .ignore)
        let connection = connection(LinkScript([channel]))
        var latencies = connection.latencies.makeAsyncIterator()
        _ = await connected(connection)
        // The first ping is written before the beat's, which would otherwise replace it.
        await waitUntil { channel.pings.count == 1 }
        await passOneBeat()
        await waitUntil { channel.pings.count == 2 }
        // The answer to the first ping arrives after the second went out: no round trip.
        channel.serve(.pong(nonce: channel.pings[0]))
        await waitUntil { await connection.pinger.linesHeard == 2 }
        clock.advance(.milliseconds(40))
        channel.serve(.pong(nonce: channel.pings[1]))
        #expect(try #require(await latencies.next()) == .milliseconds(40))
        await connection.stop()
    }

    @Test func aPingAcknowledgesEveryEightKilobytesReceived() async throws {
        let channel = PingChannel(pongs: .ignore)
        let connection = connection(LinkScript([channel]))
        _ = await connected(connection)
        await waitUntil { channel.pings.count == 1 }
        let text = String(repeating: "x", count: 3_000)
        var served = channel.greetingBytes
        for _ in 1...3 {
            #expect(channel.pings.count == 1)
            let line = try LineCodec.encode(ServerMessage.error(text))
            channel.serve(.error(text))
            served += Int64(line.count)
            await waitUntil { await connection.pinger.linesHeard >= Int(served / 3_000) }
        }
        // Three lines of 3 KB pass 8 KiB: one acknowledgement, without waiting for a beat.
        await waitUntil { channel.pings.count == 2 }
        #expect(channel.acknowledged.last == served)
        #expect(clock.elapsed == .zero)
        await connection.stop()
    }

    @Test func anOlderHostIsNeverPingedAndACheckReopensTheLink() async throws {
        let first = PingChannel(host: .older)
        let second = PingChannel(host: .older)
        let script = LinkScript([first, second])
        let connection = connection(script)
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .connected])
        // Enough lines to owe an acknowledgement: still no ping.
        first.serve(.error(String(repeating: "x", count: 2 * LinkAck.ackEveryBytes)))
        await waitUntil { await connection.pinger.linesHeard == 2 }
        #expect(clock.waiting == 0)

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
        _ = await connected(connection)
        // The first ping's pong is in: nothing that came before can answer the probe.
        await waitUntil { await connection.pinger.linesHeard == 2 }

        await connection.checkNow()
        await waitUntil { await connection.pinger.linesHeard == 3 }
        await waitUntil { clock.waiting(for: timing.probeTimeout) == 1 }
        clock.advance(timing.probeTimeout)
        await waitUntil { clock.waiting(for: timing.probeTimeout) == 0 }
        try await Task.sleep(for: .milliseconds(20))
        #expect(!channel.isClosed)
        #expect(await script.calls == 1)
        #expect(resets.value == 0)
        await connection.stop()
    }

    @Test func anyLineAnswersAProbe() async throws {
        let channel = PingChannel()
        let connection = connection(LinkScript([channel]))
        _ = await connected(connection)
        // The first ping's pong is in: nothing that came before can answer the probe.
        await waitUntil { await connection.pinger.linesHeard == 2 }
        channel.set(pongs: .ignore)
        await connection.checkNow()
        channel.serve(.projects([]))
        await waitUntil { await connection.pinger.linesHeard == 3 }
        await waitUntil { clock.waiting(for: timing.probeTimeout) == 1 }
        clock.advance(timing.probeTimeout)
        await waitUntil { clock.waiting(for: timing.probeTimeout) == 0 }
        try await Task.sleep(for: .milliseconds(20))
        #expect(!channel.isClosed)
        await connection.stop()
    }

    /// After wake or a network change: a dead link is replaced one probe timeout after the
    /// check (2 s by default), not after the heartbeat's 8.
    @Test func anUnansweredProbeDeclaresTheLinkDead() async throws {
        let first = PingChannel()
        let second = PingChannel()
        let connection = connection(LinkScript([first, second]))
        var states = await connected(connection)
        // The first ping's pong is in: nothing that came before can answer the probe.
        await waitUntil { await connection.pinger.linesHeard == 2 }
        first.set(pongs: .ignore)

        await connection.checkNow()
        // A second check replaces the first probe: only its timeout counts.
        await connection.checkNow()
        try await Task.sleep(for: .milliseconds(20))
        await waitUntil { clock.waiting(for: timing.probeTimeout) == 1 }
        // Pings not yet written are replaced by the newest, so two or three went out.
        #expect((2...3).contains(first.pings.count))
        clock.advance(timing.probeTimeout)

        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(first.isClosed)
        #expect(resets.value == 1)
        #expect(sleeper.recorded.isEmpty)
        #expect(clock.elapsed == timing.probeTimeout)
        await connection.stop()
    }

    @Test func aProbeAnsweredByAnOlderLinkIsIgnored() async throws {
        let first = PingChannel(pongs: .ignore)
        let second = PingChannel(pongs: .ignore)
        let connection = connection(LinkScript([first, second]))
        var states = await connected(connection)
        await connection.checkNow()
        await waitUntil { clock.waiting(for: timing.probeTimeout) == 1 }

        // The link drops on its own before the probe times out; the new one is not judged by it.
        await first.close()
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        clock.advance(timing.probeTimeout)
        try await Task.sleep(for: .milliseconds(20))
        #expect(!second.isClosed)
        await connection.stop()
    }

    @Test func aFailedPingWriteMeansTheLinkIsDead() async throws {
        let first = PingChannel()
        let second = PingChannel()
        let connection = connection(LinkScript([first, second]))
        var states = await connected(connection)

        first.failWrites()
        clock.advance(beat)
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(first.isClosed)
        #expect(resets.value == 1)
        #expect(sleeper.recorded.isEmpty)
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

    /// Audit finding 4: an attempt stuck behind a hung master used to wait for as long as
    /// ssh lived. Now a channel that delivers nothing within the deadline is replaced.
    @Test func aChannelThatNeverSpeaksIsReplacedAfterTheHelloDeadline() async throws {
        let silent = FakeChannel(afterHello: .silent)
        let channel = PingChannel()
        let connection = connection(LinkScript([silent, channel]))
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next() == .connecting)
        await waitUntil { clock.waiting(for: timing.helloTimeout) == 1 }

        clock.advance(timing.helloTimeout - .milliseconds(1))
        try await Task.sleep(for: .milliseconds(20))
        #expect(!silent.isClosed)
        clock.advance(.milliseconds(1))
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(silent.isClosed)
        #expect(resets.value == 1)
        #expect(sleeper.recorded.isEmpty)
        // The live link's deadline is gone: it never closes a host that has spoken.
        #expect(clock.waiting(for: timing.helloTimeout) == 0)
        await connection.stop()
    }

    /// The deadline is cancelled when the host speaks; one that fires anyway (it was already
    /// past its sleep) must not close a link that is up, nor a later one.
    @Test func aHelloDeadlineThatFiresLateClosesNothing() async throws {
        let channel = PingChannel()
        let script = LinkScript([channel])
        let connection = connection(script)
        _ = await connected(connection)
        let generation = await connection.generation
        await connection.expireHello(on: channel, since: clock.now, generation: generation)
        await connection.expireHello(on: channel, since: clock.now, generation: generation - 1)
        try await Task.sleep(for: .milliseconds(20))
        #expect(!channel.isClosed)
        #expect(await script.calls == 1)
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

    @Test func theDefaultsFindADeadLinkInUnderTenSeconds() {
        let heartbeat = Heartbeat.default
        #expect(heartbeat == Heartbeat(interval: .seconds(2), silenceLimit: .seconds(6), probeTimeout: .seconds(2)))
        #expect(timing.helloTimeout == .seconds(12))
        #expect(heartbeat.silenceLimit + heartbeat.interval < .seconds(10))
        // An older host keeps the limits it was built for.
        #expect(Heartbeat.legacy == Heartbeat(interval: .seconds(15), silenceLimit: .seconds(30), probeTimeout: .seconds(3)))
    }

    /// Each live link's snapshot says what its host announced; a link that ends announces nothing.
    @Test func theAnnouncedFeaturesFollowTheLink() async throws {
        let connection = connection(LinkScript([PingChannel(host: .pingOnly)]))
        var features = connection.features.makeAsyncIterator()
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .connected])
        #expect(await features.next() == [.ping])
        await connection.stop()
        #expect(await features.next() == [])
        #expect(await features.next() == nil)
    }

    /// A snapshot whose `features` is not a list announces nothing, and the link is never pinged.
    @Test func aMalformedFeatureListAnnouncesNothing() async throws {
        let channel = PingChannel(host: .malformed)
        let connection = connection(LinkScript([channel]))
        var features = connection.features.makeAsyncIterator()
        var messages = connection.messages.makeAsyncIterator()
        await connection.start()
        #expect(await messages.next() == PingChannel.snapshot)
        #expect(await features.next() == [])
        clock.advance(.seconds(60))
        #expect(channel.pings.isEmpty)
        await connection.stop()
    }

    /// Review round 1, finding 3: a host from before `linkAck` answers a ping in turn,
    /// behind a slow request. It is pinged every 15 s with plain nonces, never at once,
    /// and is not declared dead before 30 s of silence.
    @Test func aHostWithoutLinkAckKeepsTheOldLimitsAndPlainNonces() async throws {
        let first = PingChannel(pongs: .ignore, host: .pingOnly)
        let second = PingChannel(host: .pingOnly)
        let connection = connection(LinkScript([first, second]))
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .connected])
        await waitUntil { clock.waiting(for: .seconds(15)) == 1 }
        #expect(first.pings.isEmpty)
        // Enough to owe an acknowledgement to a newer host: this one gets none.
        first.serve(.error(String(repeating: "x", count: 2 * LinkAck.ackEveryBytes)))
        await waitUntil { await connection.pinger.linesHeard == 2 }

        clock.advance(.seconds(15))
        await waitUntil { first.pings == [1] && clock.waiting(for: .seconds(15)) == 1 }
        #expect(!first.isClosed)
        #expect(first.acknowledged.isEmpty)
        clock.advance(.seconds(15))
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(first.isClosed)
        #expect(clock.elapsed == .seconds(30))
        await connection.stop()
    }

    /// Review round 1, finding 2: a long line on a slow link completes nothing for many
    /// seconds. Its bytes arriving are proof of life; when they stop, the link is dead.
    @Test func aLineThatTricklesInForTenSecondsIsNotSilence() async throws {
        let first = PingChannel(pongs: .ignore)
        let second = PingChannel()
        let connection = connection(LinkScript([first, second]))
        var states = await connected(connection)
        for _ in 1...5 {
            first.trickle(20_000)
            await passOneBeat()
        }
        #expect(clock.elapsed == .seconds(10))
        #expect(!first.isClosed)
        #expect(await connection.pinger.linesHeard == 1)

        // The bytes stop: silence is counted from the last beat that saw any.
        while !first.isClosed {
            await passOneBeat { first.isClosed }
        }
        #expect(clock.elapsed == .seconds(16))
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        await connection.stop()
    }

    @Test func bytesOfAnUnfinishedLineAnswerAProbe() async throws {
        let channel = PingChannel()
        let script = LinkScript([channel])
        let connection = connection(script)
        _ = await connected(connection)
        await waitUntil { await connection.pinger.linesHeard == 2 }
        channel.set(pongs: .ignore)
        await connection.checkNow()
        await waitUntil { clock.waiting(for: timing.probeTimeout) == 1 }
        channel.trickle(Pinger.progressFloorBytes)
        clock.advance(timing.probeTimeout)
        await waitUntil { clock.waiting(for: timing.probeTimeout) == 0 }
        try await Task.sleep(for: .milliseconds(20))
        #expect(!channel.isClosed)
        #expect(await script.calls == 1)
        await connection.stop()
    }

    /// The first line is the snapshot, up to 1 MiB: on a slow link it takes longer than the
    /// hello deadline. While its bytes arrive the deadline is renewed; when they stop it ends
    /// the channel.
    @Test func aSnapshotThatTricklesInRenewsTheHelloDeadline() async throws {
        let slow = PingChannel(greets: false)
        let stuck = PingChannel(greets: false)
        let last = PingChannel()
        let connection = connection(LinkScript([slow, stuck, last]))
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next() == .connecting)
        for _ in 1...2 {
            await waitUntil { clock.waiting(for: timing.helloTimeout) == 1 }
            slow.trickle(100_000)
            clock.advance(timing.helloTimeout)
            await waitUntil { clock.waiting(for: timing.helloTimeout) == 1 }
            #expect(!slow.isClosed)
        }
        slow.greet()
        #expect(await states.next() == .connected)
        #expect(clock.elapsed == .seconds(24))
        #expect(clock.waiting(for: timing.helloTimeout) == 0)

        // The next channel delivers some bytes and then nothing: one renewal, then the end.
        await slow.close()
        #expect(await states.next() == .reconnecting(attempt: 1))
        await waitUntil { clock.waiting(for: timing.helloTimeout) == 1 }
        stuck.trickle(10_000)
        clock.advance(timing.helloTimeout)
        await waitUntil { clock.waiting(for: timing.helloTimeout) == 1 }
        #expect(!stuck.isClosed)
        // A few bytes more are not enough to renew it again.
        stuck.trickle(10)
        clock.advance(timing.helloTimeout)
        #expect(await states.next(2) == [.reconnecting(attempt: 2), .connected])
        #expect(stuck.isClosed)
        await connection.stop()
    }

    /// Review round 2, N4: the hello phase has an end, however steadily the first line
    /// trickles in: 60 s in all.
    @Test func aSnapshotThatNeverFinishesEndsTheHelloPhaseAfterAMinute() async throws {
        let endless = PingChannel(greets: false)
        let next = PingChannel()
        let connection = connection(LinkScript([endless, next]))
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next() == .connecting)
        #expect(timing.helloLimit == .seconds(60))
        // Renewed at 12, 24, 36 and 48 s while bytes arrive; at 60 s it is over all the same.
        for _ in 1...5 {
            await waitUntil { clock.waiting(for: timing.helloTimeout) == 1 }
            #expect(!endless.isClosed)
            endless.trickle(50_000)
            clock.advance(timing.helloTimeout)
        }
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(endless.isClosed)
        #expect(clock.elapsed == .seconds(60))
        await connection.stop()
    }

    /// N4: a byte now and then is not life. One byte every beat keeps nothing alive, and
    /// the link dies as if it were silent; 1 KiB a second keeps it.
    @Test func aByteNowAndThenIsSilenceButAKilobyteASecondIsNot() async throws {
        let dripping = PingChannel(pongs: .ignore)
        let slow = PingChannel(pongs: .ignore)
        let connection = connection(LinkScript([dripping, slow, PingChannel()]))
        var states = await connected(connection)
        while !dripping.isClosed {
            dripping.trickle(1)
            await passOneBeat { dripping.isClosed }
        }
        #expect(clock.elapsed == .seconds(6))
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])

        await waitUntil { clock.waiting(for: beat) == 1 }
        for _ in 1...10 {
            slow.trickle(2_048)
            await passOneBeat()
        }
        #expect(clock.elapsed == .seconds(26))
        #expect(!slow.isClosed)
        await connection.stop()
    }

    /// N4: what arrived before a probe cannot answer it. Bytes that were already there
    /// when the check began do not count; the link is dead unless something comes after.
    @Test func bytesFromBeforeAProbeDoNotAnswerIt() async throws {
        let first = PingChannel()
        let second = PingChannel()
        let connection = connection(LinkScript([first, second]))
        var states = await connected(connection)
        await waitUntil { await connection.pinger.linesHeard == 2 }
        first.set(pongs: .ignore)
        first.trickle(100_000)
        await connection.checkNow()
        await waitUntil { clock.waiting(for: timing.probeTimeout) == 1 }
        clock.advance(timing.probeTimeout)
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(first.isClosed)
        await connection.stop()
    }
}

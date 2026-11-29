import Darwin
import Foundation
import Synchronization
import Testing
@testable import MCHost

/// A `BrokerTransport` over a `FakeBroker`, a recorded launcher and a clock the test moves.
struct TransportFixture {
    static let id = FakeBroker.sessionId
    static let answer = Data(#"{"type":"control_response"}"#.utf8)

    let root: BrokerRoot
    let paths: BrokerPaths
    let fake: FakeBroker
    let clock = ManualBrokerClock()
    let launches = RecordedLaunches()

    init(records: [JournalRecord] = []) throws {
        root = try BrokerRoot()
        paths = BrokerPaths(dataRoot: root.url)
        fake = FakeBroker(records: records)
        // The launcher only starts a program that is installed.
        let binary = paths.installedBinary(build: FakeBroker.build)
        try FileManager.default.createDirectory(
            at: binary.deletingLastPathComponent(), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: binary)
        chmod(binary.path, 0o700)
    }

    var args: BrokerArguments {
        BrokerArguments(
            sessionId: Self.id, dataRoot: root.url,
            agent: TransportSpec(
                executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "cat"], environment: ["PATH": "/usr/bin:/bin"],
                workingDirectory: URL(fileURLWithPath: "/tmp", isDirectory: true)),
            ephemeralPrefixes: [], keepAwake: false, detach: false)
    }

    var launcher: BrokerLauncher { BrokerLauncher(paths: paths, runner: launches.runner, clock: clock.clock) }

    func transport(
        _ mode: BrokerTransport.Mode, limits: BrokerTransport.Limits = .patient,
        isLocked: @escaping @Sendable (URL) -> Bool = { _ in false },
        journal: @escaping @Sendable (URL) -> TransportReplay? = { _ in nil }
    ) -> BrokerTransport {
        BrokerTransport(
            mode: mode, paths: paths, launcher: launcher, connect: fake.connect, build: FakeBroker.build, clock: clock.clock,
            limits: limits, journal: journal, isLocked: isLocked)
    }

    /// A transport that is attached, with its events.
    func attached(limits: BrokerTransport.Limits = .patient) async throws -> (BrokerTransport, EventReader) {
        let transport = transport(.attach(sessionId: Self.id), limits: limits)
        let events = EventReader(try transport.start())
        _ = await transport.replay()
        return (transport, events)
    }

    func cleanUp() { root.cleanUp() }
}

@Suite struct BrokerTransportTests {
    private typealias F = TransportFixture
    private static let crashed = AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: "")

    @Test func aFreshLaunchHasNoReplay() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let transport = f.transport(.launch(f.args))
        #expect(await transport.replay() == nil)
        let events = EventReader(try transport.start())
        #expect(await transport.replay() == nil)
        #expect(await transport.identity() == FakeBroker.agent)
        // What the agent writes, from its first line on, is live.
        f.fake.emit("ready")
        #expect(await events.next() == .line(Data("ready".utf8)))
        #expect(f.launches.requests.count == 1)
        #expect(f.fake.hellos == [.hello(protocols: [1], build: FakeBroker.build, afterSeq: nil)])
    }

    @Test func attachingYieldsTheReplayThenOnlyNewLines() async throws {
        let (r1, r2, r3) = (FakeBroker.rec(1, .hostToAgent, "init", id: UUID()), FakeBroker.rec(2, .agentToHost, "a"), FakeBroker.rec(3, .agentToHost, "b"))
        let f = try F(records: [r1, r2, r3])
        defer { f.cleanUp() }
        let transport = f.transport(.attach(sessionId: F.id))
        let events = EventReader(try transport.start())
        #expect(await transport.replay() == TransportReplay(records: [r1, r2, r3], gaps: [], exit: nil))
        let r4 = FakeBroker.rec(4, .agentToHost, "c")
        f.fake.emit(r4)
        // r1...r3 are not repeated as live lines.
        #expect(await events.next() == .line(r4.line))
        #expect(f.launches.requests.isEmpty)
    }

    @Test func aWriteWaitsForWrittenAndSurvivesOneReconnect() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (transport, _) = try await f.attached()
        f.fake.dropConnectionAfterReceiving(1)
        try await transport.write(F.answer)
        // The same id, twice: the broker applied it once.
        #expect(f.fake.receivedWrites.map(\.id).count == 2)
        #expect(Set(f.fake.receivedWrites.map(\.id)).count == 1)
        #expect(f.fake.appliedWrites == [F.answer])
    }

    @Test func aRefusedWriteThrowsAndNothingIsAssumedSent() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (transport, _) = try await f.attached()
        f.fake.refuseWrites("disk full")
        await #expect(throws: TransportFailure.writeFailed(errno: ENOSPC)) { try await transport.write(F.answer) }
        #expect(f.fake.appliedWrites.isEmpty)
    }

    @Test func detachingLeavesTheBrokerAlone() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (transport, events) = try await f.attached()
        await transport.detach()
        #expect(f.fake.receivedStops == 0)
        #expect(f.fake.isRunning)
        #expect(!f.fake.hasHost)
        // The agent has not exited: the stream just ends.
        #expect(await events.rest() == [])
        #expect(await transport.identity() == nil)
        await #expect(throws: TransportFailure.notRunning) { try await transport.write(F.answer) }
    }

    @Test func stoppingAsksTheBrokerAndReportsTheAgentsExit() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (transport, events) = try await f.attached()
        #expect(await transport.stop(grace: .seconds(5)).reason == .requested)
        #expect(f.fake.received.last == .stop(graceMs: 5_000))
        #expect(await events.rest() == [.exited(FakeBroker.requestedExit)])
    }

    @Test func theBrokerVanishingIsACrash() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (transport, events) = try await f.attached()
        f.fake.vanish()
        #expect(await events.rest().last == .exited(Self.crashed))
        #expect(await transport.failure() == .gone)
    }

    @Test func identityIsTheAgentsNotTheBrokers() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let transport = f.transport(.attach(sessionId: F.id))
        #expect(await transport.identity() == nil)
        _ = try transport.start()
        #expect(await transport.identity() == f.fake.welcome.agent)
    }

    // MARK: Reaching the broker

    @Test func aTransportStartsOnceAndOnlyForASessionItCanName() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let transport = f.transport(.attach(sessionId: F.id))
        _ = try transport.start()
        #expect(throws: TransportFailure.spawnFailed(errno: EBUSY)) { _ = try transport.start() }
        _ = await transport.replay()
        #expect(f.fake.connects == 1)
        // A name that is no session id never becomes a path.
        for hostile in ["", "../../etc", "-rf", F.id + "/..", "6f9619ff-8b86-d011-b42d-00c04fc964f\u{0}"] {
            let refused = f.transport(.attach(sessionId: hostile))
            #expect(throws: TransportFailure.spawnFailed(errno: EINVAL)) { _ = try refused.start() }
            #expect(await refused.replay() == nil)
        }
        // A data folder whose socket would not fit `sun_path`.
        let deep = BrokerPaths(dataRoot: f.root.url.appendingPathComponent(String(repeating: "d", count: 120), isDirectory: true))
        let unreachable = BrokerTransport(
            mode: .attach(sessionId: F.id), paths: deep, launcher: f.launcher, connect: f.fake.connect, build: FakeBroker.build)
        #expect(throws: TransportFailure.spawnFailed(errno: EINVAL)) { _ = try unreachable.start() }
        #expect(f.fake.connects == 1)
    }

    @Test func aBrokerThatCouldNotBeLaunchedSaysWhy() async throws {
        let f = try F()
        defer { f.cleanUp() }
        // 73: the session's folder already holds a journal.
        f.launches.answer([.success(BrokerStatus.unusable)])
        let transport = f.transport(.launch(f.args))
        let events = EventReader(try transport.start())
        #expect(await transport.failure() == .launch(.status(73)))
        // No agent was seen to exit, so the stream says no such thing.
        #expect(await events.rest() == [])
        #expect(await transport.replay() == nil)
        #expect(await transport.identity() == nil)
        #expect(await transport.stop(grace: .seconds(1)) == Self.crashed)
        await #expect(throws: TransportFailure.notRunning) { try await transport.write(F.answer) }
        #expect(f.fake.connects == 0)
    }

    @Test func busyAndSilentClosesAreTriedAgainWithBackoff() async throws {
        let f = try F()
        defer { f.cleanUp() }
        f.fake.closeSilently(times: 1)
        f.fake.answerBusy(times: 2)
        f.fake.failConnects([.failed(errno: EMFILE)])
        let transport = f.transport(.attach(sessionId: F.id))
        _ = try transport.start()
        // The first try fails to connect; the second waits for the first backoff, all of it.
        #expect(await f.clock.waitForSleepers())
        #expect(f.fake.connects == 1)
        f.clock.advance(by: .milliseconds(49))
        #expect(f.clock.sleepers == 1)
        #expect(f.fake.connects == 1)
        f.clock.advance(by: .milliseconds(1))
        #expect(await eventually { f.fake.hellos.count == 1 })
        #expect(await f.clock.driving { await transport.failure() } == nil)
        #expect(f.fake.connects == 5)
        #expect(f.fake.hellos.count == 4)
        #expect(await transport.identity() == FakeBroker.agent)
    }

    @Test func aBrokerThatStaysBusyIsGivenUpVisibly() async throws {
        let f = try F()
        defer { f.cleanUp() }
        f.fake.answerBusy(times: 100)
        let transport = f.transport(.attach(sessionId: F.id))
        let events = EventReader(try transport.start())
        #expect(await f.clock.driving(by: .milliseconds(500)) { await transport.failure() } == .busy)
        // It was asked again and again, for half a minute and no longer.
        #expect(f.fake.hellos.count > 2)
        #expect(f.fake.hellos.count <= 61)
        #expect(f.clock.clock.now() >= .seconds(30))
        // Another host has the session: the agent runs, and the stream does not say it ended.
        #expect(await events.rest() == [])
        #expect(await transport.replay() == nil)
    }

    @Test func aBrokerThatCannotBeTrustedIsNotTriedAgain() async throws {
        let other = BrokerWelcome(
            protocol: 1, build: FakeBroker.build, sessionId: "00000000-0000-4000-8000-000000000001", agent: FakeBroker.agent,
            firstSeq: 1, lastSeq: 0, agentRunning: true)
        let later = BrokerWelcome(
            protocol: 2, build: FakeBroker.build, sessionId: F.id, agent: FakeBroker.agent, firstSeq: 1, lastSeq: 0, agentRunning: true)
        let cases: [(@Sendable (FakeBroker) -> Void, BrokerFailure)] = [
            ({ $0.answerFirst(.unsupported(protocols: [7])) }, .unsupported(protocols: [7])),
            ({ $0.answerFirst(.pong) }, .invalid),
            ({ $0.setWelcome(other) }, .invalid),
            ({ $0.setWelcome(later) }, .invalid),
            ({ $0.failConnects([.rejected]) }, .invalid),
            ({ $0.failConnects([.gone]) }, .gone),
        ]
        for (script, expected) in cases {
            let f = try F()
            defer { f.cleanUp() }
            script(f.fake)
            let transport = f.transport(.attach(sessionId: F.id))
            let events = EventReader(try transport.start())
            #expect(await transport.failure() == expected)
            #expect(f.fake.connects == 1)
            // Only a broker that is gone is an end. Nothing else says what the agent does.
            #expect(await events.rest() == (expected == .gone ? [.exited(Self.crashed)] : []))
            #expect(!f.fake.hasHost)
        }
    }

    @Test func aBrokerThatAcceptsAndSaysNothingIsNotWaitedFor() async throws {
        let f = try F()
        defer { f.cleanUp() }
        var limits = BrokerTransport.Limits.patient
        limits.helloTimeout = .seconds(10)
        limits.backoff = []
        f.fake.ignoreHellos(times: 1)
        let transport = f.transport(.attach(sessionId: F.id), limits: limits)
        _ = try transport.start()
        #expect(await eventually { f.fake.hellos.count == 1 })
        #expect(await f.clock.waitForSleepers())
        f.clock.advance(by: .seconds(9))
        #expect(f.clock.sleepers == 1)
        f.clock.advance(by: .seconds(1))
        #expect(await transport.failure() == .unreachable)
    }

    // MARK: The replay

    @Test func aReplayKeepsGapsDropsAndTheHostsOwnLines() async throws {
        let own = FakeBroker.rec(1, .hostToAgent, "initialize", id: UUID())
        let f = try F(records: [own])
        defer { f.cleanUp() }
        let drop = JournalDrop(seq: 5, bytes: 9_000_000)
        let kept = FakeBroker.rec(6, .agentToHost, "result")
        f.fake.gap(2...4)
        f.fake.drop(drop)
        f.fake.emit(kept)
        let (transport, events) = try await f.attached()
        #expect(await transport.replay() == TransportReplay(records: [own, kept], gaps: [2...4], drops: [drop], exit: nil))
        #expect(await transport.position() == 6)
        // The replay's gaps are told where the live ones are.
        var missing = transport.gaps.makeAsyncIterator()
        #expect(await missing.next() == 2...4)
        f.fake.emit("next")
        #expect(await events.next() == .line(Data("next".utf8)))
        #expect(await transport.position() == 7)
    }

    @Test func aConnectionLostInTheMiddleOfAReplayStartsTheReplayOver() async throws {
        let (r1, r2) = (FakeBroker.rec(1, .agentToHost, "a"), FakeBroker.rec(2, .agentToHost, "b"))
        let f = try F(records: [r1, r2])
        defer { f.cleanUp() }
        f.fake.holdReplay()
        let transport = f.transport(.attach(sessionId: F.id))
        _ = try transport.start()
        #expect(await eventually { f.fake.hellos.count == 1 })
        f.fake.tell(.record(r1))
        f.fake.dropConnection()
        // The attach was not through, so the next try waits for the backoff.
        #expect(await f.clock.driving(by: .milliseconds(50)) { await eventually { f.fake.hellos.count == 2 } })
        f.fake.releaseReplay()
        // Each record once, and the second hello asked for everything again.
        #expect(await transport.replay() == TransportReplay(records: [r1, r2], gaps: [], exit: nil))
        #expect(f.fake.hellos.last == .hello(protocols: [1], build: FakeBroker.build, afterSeq: nil))
    }

    @Test func aReplayNeverKeepsANumberTwice() async throws {
        let kept = FakeBroker.rec(3, .agentToHost, "c")
        let f = try F(records: [kept])
        defer { f.cleanUp() }
        f.fake.holdReplay()
        let transport = f.transport(.attach(sessionId: F.id))
        _ = try transport.start()
        #expect(await eventually { f.fake.hellos.count == 1 })
        // A broker that repeats itself, or says two things about one number.
        f.fake.tell(.gap(from: 1, to: 2))
        f.fake.tell(.gap(from: 1, to: 2))
        f.fake.tell(.dropped(JournalDrop(seq: 2, bytes: 5)))
        f.fake.tell(.record(FakeBroker.rec(1, .agentToHost, "a")))
        f.fake.releaseReplay()
        #expect(await transport.replay() == TransportReplay(records: [kept], gaps: [1...2], exit: nil))
        #expect(await transport.position() == 3)
    }

    @Test func aReplayThatNeverArrivesIsNotWaitedFor() async throws {
        let f = try F(records: [FakeBroker.rec(1, .agentToHost, "a")])
        defer { f.cleanUp() }
        var limits = BrokerTransport.Limits.patient
        limits.replayTimeout = .seconds(60)
        limits.backoff = []
        f.fake.holdReplay()
        let transport = f.transport(.attach(sessionId: F.id), limits: limits)
        _ = try transport.start()
        #expect(await eventually { f.fake.hellos.count == 1 })
        // The replay's time passes, however often it takes to see that the welcome was read.
        #expect(await f.clock.driving(by: .seconds(60)) { await transport.failure() } == .unreachable)
        #expect(await transport.replay() == nil)
        #expect(f.fake.hellos.count == 1)
    }

    @Test func aReplayThatEndsInAnExitIsADeadSessionAndSaysWhatWasLost() async throws {
        let r1 = FakeBroker.rec(1, .agentToHost, "a")
        let f = try F(records: [r1])
        defer { f.cleanUp() }
        // The broker gave up two of the agent's last lines: an incomplete end.
        let exit = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "", lost: 2)
        f.fake.exit(exit)
        let transport = f.transport(.attach(sessionId: F.id))
        let events = EventReader(try transport.start())
        #expect(await transport.replay() == TransportReplay(records: [r1], gaps: [], exit: exit))
        #expect(await events.rest() == [.exited(exit)])
        #expect(await transport.identity() == nil)
        #expect(await transport.stop(grace: .seconds(1)).lost == 2)
        await #expect(throws: TransportFailure.notRunning) { try await transport.write(F.answer) }
    }

    @Test func moreReplayThanAJournalHoldsIsRefused() async throws {
        let records = (1...3).map { FakeBroker.rec(Int64($0), .agentToHost, "line \($0)") }
        var items = BrokerTransport.Limits.patient
        items.maxReplayItems = 2
        var bytes = BrokerTransport.Limits.patient
        bytes.maxReplayBytes = 10
        for limits in [items, bytes] {
            let f = try F(records: records)
            defer { f.cleanUp() }
            let transport = f.transport(.attach(sessionId: F.id), limits: limits)
            let events = EventReader(try transport.start())
            #expect(await transport.failure() == .invalid)
            #expect(await transport.replay() == nil)
            #expect(await events.rest() == [])
        }
    }

    // MARK: Live

    @Test func nothingIsShownTwiceAndTheHostsOwnLinesAreNoOutput() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (transport, events) = try await f.attached()
        let first = FakeBroker.rec(1, .agentToHost, "a")
        f.fake.emit(first)
        #expect(await events.next() == .line(first.line))
        // A repeat, the host's own line, a gap, a drop inside the gap, and answers nobody asked for.
        f.fake.tell(.record(first))
        f.fake.tell(.record(FakeBroker.rec(2, .hostToAgent, "own", id: UUID())))
        f.fake.tell(.gap(from: 3, to: 5))
        f.fake.tell(.gap(from: 9, to: 7))
        f.fake.tell(.dropped(JournalDrop(seq: 4, bytes: 1)))
        f.fake.tell(.pong)
        f.fake.tell(.busy)
        f.fake.tell(.unknown)
        f.fake.tell(.written(id: UUID(), seq: 9))
        f.fake.tell(.refused(id: UUID(), reason: "disk full"))
        f.fake.tell(.record(FakeBroker.rec(6, .agentToHost, "b")))
        #expect(await events.next() == .line(Data("b".utf8)))
        #expect(await transport.position() == 6)
        // The gap is told, once, and only the part that was not seen: a later one overlaps it.
        f.fake.tell(.gap(from: 5, to: 8))
        f.fake.tell(.gap(from: 1, to: 8))
        f.fake.tell(.record(FakeBroker.rec(9, .agentToHost, "c")))
        #expect(await events.next() == .line(Data("c".utf8)))
        var missing = transport.gaps.makeAsyncIterator()
        #expect(await missing.next() == 3...5)
        #expect(await missing.next() == 7...8)
        await transport.detach()
        #expect(await missing.next() == nil)
    }

    @Test func aLineTheBrokerCouldNotKeepIsReportedAsOversized() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (transport, events) = try await f.attached()
        f.fake.drop(JournalDrop(seq: 1, bytes: 9_000_000))
        #expect(await events.next() == .oversizedLine(bytes: 9_000_000))
        #expect(await transport.position() == 1)
    }

    @Test func aReconnectNamesWhatItHasAndRepeatsNothing() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (_, events) = try await f.attached()
        f.fake.emit("a")
        #expect(await events.next() == .line(Data("a".utf8)))
        f.fake.dropConnection()
        // Written while nobody was attached: it comes with the reconnect, once.
        f.fake.emit("b")
        #expect(await eventually { f.fake.hellos.count == 2 })
        #expect(f.fake.hellos.last == .hello(protocols: [1], build: FakeBroker.build, afterSeq: 1))
        f.fake.emit("c")
        #expect(await events.next() == .line(Data("b".utf8)))
        #expect(await events.next() == .line(Data("c".utf8)))
    }

    @Test func aBrokerThatWelcomesAndDropsEveryTimeIsGivenUp() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (transport, events) = try await f.attached()
        f.fake.dropAfterEveryWelcome()
        f.fake.dropConnection()
        // No connection is of use any more: the tries run out as they do for a broker that never answers.
        #expect(await f.clock.driving { await events.rest() } == [])
        #expect(await transport.failure() == .unreachable)
        #expect(f.fake.hellos.count == 1 + BrokerTransport.Limits().backoff.count + 1)
    }

    @Test func aConnectionThatWasOfUseStartsTheTriesOver() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (_, events) = try await f.attached()
        // The first loss is tried at once. It brings nothing, so the next one waits.
        f.fake.dropConnection()
        #expect(await eventually { f.fake.hellos.count == 2 && f.clock.sleepers == 0 })
        f.fake.dropConnection()
        #expect(await f.clock.waitForSleepers())
        #expect(f.fake.hellos.count == 2)
        f.clock.advance(by: .milliseconds(50))
        #expect(await eventually { f.fake.hellos.count == 3 && f.clock.sleepers == 0 })
        // A message came: the next loss is tried at once again.
        f.fake.emit("a")
        #expect(await events.next() == .line(Data("a".utf8)))
        f.fake.dropConnection()
        #expect(await eventually { f.fake.hellos.count == 4 && f.clock.sleepers == 0 })
        // Nothing came, but the connection lasted: at once again.
        f.clock.advance(by: .seconds(5))
        f.fake.dropConnection()
        #expect(await eventually { f.fake.hellos.count == 5 && f.clock.sleepers == 0 })
    }

    @Test func anotherJournalOrAnotherAgentAfterAReconnectIsNotThisSession() async throws {
        let stranger = ProcessIdentity(pid: 99, pgid: 99, startedAt: FakeBroker.now)
        let welcomes = [
            BrokerWelcome(protocol: 1, build: FakeBroker.build, sessionId: F.id, agent: FakeBroker.agent, firstSeq: 1, lastSeq: 1, agentRunning: true),
            BrokerWelcome(protocol: 1, build: FakeBroker.build, sessionId: F.id, agent: stranger, firstSeq: 1, lastSeq: 2, agentRunning: true),
        ]
        for welcome in welcomes {
            let f = try F(records: [FakeBroker.rec(1, .agentToHost, "a"), FakeBroker.rec(2, .agentToHost, "b")])
            defer { f.cleanUp() }
            let (transport, events) = try await f.attached()
            f.fake.setWelcome(welcome)
            f.fake.dropConnection()
            #expect(await events.rest() == [])
            #expect(await transport.failure() == .invalid)
        }
    }

    @Test func aSlowReaderHoldsTheSocketBackInsteadOfGrowing() async throws {
        var lines = BrokerTransport.Limits.patient
        lines.maxQueuedLines = 2
        var bytes = BrokerTransport.Limits.patient
        bytes.maxQueuedBytes = 10
        // By count: two wait and one is in hand. By size: one of six bytes waits and one is in hand.
        for (limits, unread) in [(lines, 3), (bytes, 4)] {
            let f = try F()
            defer { f.cleanUp() }
            let (transport, events) = try await f.attached(limits: limits)
            for index in 1...6 { f.fake.emit("line \(index)") }
            #expect(await eventually { f.fake.unread == unread })
            #expect(await transport.position() == 0)
            for index in 1...6 { #expect(await events.next() == .line(Data("line \(index)".utf8))) }
            #expect(f.fake.unread == 0)
            #expect(await transport.position() == 6)
        }
    }

    @Test func aStreamNobodyReadsIsDroppedAndTheConnectionStays() async throws {
        let f = try F()
        defer { f.cleanUp() }
        var limits = BrokerTransport.Limits.patient
        limits.maxQueuedLines = 1
        let transport = f.transport(.attach(sessionId: F.id), limits: limits)
        do {
            let events = EventReader(try transport.start())
            _ = await transport.replay()
            f.fake.emit("a")
            #expect(await events.next() == .line(Data("a".utf8)))
        }
        // The stream is gone: lines are read and dropped, so the broker is never held back.
        for index in 1...5 { f.fake.emit("line \(index)") }
        #expect(await eventually { f.fake.unread == 0 })
        try await transport.write(F.answer)
        #expect(f.fake.appliedWrites == [F.answer])
        #expect(await transport.stop(grace: .seconds(1)) == FakeBroker.requestedExit)
    }

    @Test func aReaderWhoseTaskIsCancelledEndsItsStream() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (transport, events) = try await f.attached()
        let reading = Task { await events.rest() }
        reading.cancel()
        #expect(await reading.value == [])
        try await transport.write(F.answer)
        #expect(f.fake.hasHost)
    }

    // MARK: A broker that is gone

    @Test func whenTheBrokerIsGoneTheJournalOnDiskSaysHowItWentOn() async throws {
        let exit = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")
        let disk = TransportReplay(
            records: [FakeBroker.rec(1, .agentToHost, "a"), FakeBroker.rec(2, .hostToAgent, "own", id: UUID()), FakeBroker.rec(3, .agentToHost, "c")],
            gaps: [4...4], drops: [JournalDrop(seq: 5, bytes: 7)], exit: exit)
        let f = try F()
        defer { f.cleanUp() }
        let asked = Mutex<[URL]>([])
        let transport = f.transport(.attach(sessionId: F.id), journal: { folder in
            asked.withLock { $0.append(folder) }
            return disk
        })
        let events = EventReader(try transport.start())
        _ = await transport.replay()
        f.fake.emit("a")
        #expect(await events.next() == .line(Data("a".utf8)))
        f.fake.vanish()
        // What was already read is not repeated; the rest follows, then the journal's exit.
        #expect(await events.rest() == [.line(Data("c".utf8)), .oversizedLine(bytes: 7), .exited(exit)])
        #expect(await transport.failure() == .gone)
        #expect(asked.withLock { $0 } == [try f.paths.folder(F.id)])
    }

    @Test func attachingToASessionWhoseBrokerIsGoneReadsItsJournal() async throws {
        let exit = AgentExit(status: 1, signal: nil, reason: .endOfStream, stderrTail: "boom", lost: 1)
        let records = [FakeBroker.rec(1, .hostToAgent, "initialize", id: UUID()), FakeBroker.rec(2, .agentToHost, "a")]
        let cases: [(TransportReplay?, AgentExit)] = [
            (TransportReplay(records: records, gaps: [3...3], drops: [JournalDrop(seq: 4, bytes: 9)], exit: exit), exit),
            // A journal without an exit is not final: the end is a crash, and the replay says no more than the journal.
            (TransportReplay(records: records, gaps: [], exit: nil), Self.crashed),
            (nil, Self.crashed),
        ]
        for (disk, expected) in cases {
            let f = try F()
            defer { f.cleanUp() }
            f.fake.vanish()
            let transport = f.transport(.attach(sessionId: F.id), journal: { _ in disk })
            let events = EventReader(try transport.start())
            #expect(await transport.replay() == disk)
            #expect(await events.rest() == [.exited(expected)])
            #expect(await transport.failure() == .gone)
        }
    }

    @Test func aReplayCutShortByTheBrokersEndIsCompletedFromTheJournal() async throws {
        let (r1, r2) = (FakeBroker.rec(1, .agentToHost, "a"), FakeBroker.rec(2, .agentToHost, "b"))
        let exit = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")
        let f = try F(records: [r1, r2])
        defer { f.cleanUp() }
        f.fake.holdReplay()
        let transport = f.transport(.attach(sessionId: F.id), journal: { _ in TransportReplay(records: [r1, r2], gaps: [], exit: exit) })
        let events = EventReader(try transport.start())
        #expect(await eventually { f.fake.hellos.count == 1 })
        f.fake.tell(.record(r1))
        f.fake.vanish()
        #expect(await f.clock.driving(by: .milliseconds(50)) { await transport.replay() } == TransportReplay(records: [r1, r2], gaps: [], exit: exit))
        #expect(await events.rest() == [.exited(exit)])
    }

    @Test func aLaunchedBrokerThatIsGoneBeforeTheHelloStillGivesItsLines() async throws {
        let exit = AgentExit(status: 2, signal: nil, reason: .endOfStream, stderrTail: "")
        let f = try F()
        defer { f.cleanUp() }
        f.fake.vanish()
        var limits = BrokerTransport.Limits.patient
        limits.maxQueuedLines = 1
        let disk = TransportReplay(records: (1...4).map { FakeBroker.rec(Int64($0), .agentToHost, "line \($0)") }, gaps: [], exit: exit)
        let transport = f.transport(.launch(f.args), limits: limits, journal: { _ in disk })
        let events = EventReader(try transport.start())
        // A launch has no replay, and whoever asks is not held up by lines nobody has read yet.
        #expect(await transport.replay() == nil)
        #expect(await transport.identity() == nil)
        await #expect(throws: TransportFailure.notRunning) { try await transport.write(F.answer) }
        #expect(await events.rest() == (1...4).map { .line(Data("line \($0)".utf8)) } + [.exited(exit)])
    }

    @Test func nobodyListeningIsNotTheEndWhileAProcessHoldsTheFolder() async throws {
        let exit = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")
        // The folder stays held: the broker lost its socket, and its agent may well run.
        let f = try F()
        defer { f.cleanUp() }
        let read = Mutex(0)
        let held = f.transport(.attach(sessionId: F.id), isLocked: { _ in true }, journal: { _ in
            read.withLock { $0 += 1 }
            return TransportReplay(records: [], gaps: [], exit: exit)
        })
        let events = EventReader(try held.start())
        _ = await held.replay()
        f.fake.vanish()
        #expect(await f.clock.driving { await events.rest() } == [])
        #expect(await held.failure() == .notListening)
        // Tried again after each wait, and the journal was never taken for the end.
        #expect(f.fake.connects == 1 + BrokerTransport.Limits().backoff.count + 1)
        #expect(read.withLock { $0 } == 0)

        // The folder is let go while the transport still tries: now the broker is gone.
        let g = try F()
        defer { g.cleanUp() }
        let checks = Mutex(0)
        let ending = g.transport(.attach(sessionId: F.id), isLocked: { _ in
            checks.withLock { count in
                count += 1
                return count <= 2
            }
        }, journal: { _ in TransportReplay(records: [], gaps: [], exit: exit) })
        let last = EventReader(try ending.start())
        _ = await ending.replay()
        g.fake.vanish()
        #expect(await g.clock.driving { await last.rest() } == [.exited(exit)])
        #expect(await ending.failure() == .gone)
        #expect(checks.withLock { $0 } == 3)
    }

    @Test func aWriteMadeBetweenTheHelloAndTheWelcomeKeepsItsPlace() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (transport, _) = try await f.attached()
        f.fake.holdWrites()
        let (first, second) = (UUID(), UUID())
        let one = Task { try? await transport.write(Data("1".utf8), id: first) }
        #expect(await eventually { f.fake.receivedWrites.count == 1 })
        // The connection breaks, and the new one's hello is not answered yet.
        f.fake.holdWelcome()
        f.fake.dropConnection()
        #expect(await eventually { f.fake.hellos.count == 2 })
        let two = Task { try? await transport.write(Data("2".utf8), id: second) }
        // Both writes wait (their two timers and the hello's watchdog sleep), and nothing was
        // sent on a connection that is not welcomed.
        #expect(await f.clock.waitForSleepers(3))
        #expect(f.fake.receivedWrites.count == 1)
        f.fake.releaseWelcome()
        #expect(await eventually { f.fake.receivedWrites.count == 3 })
        // The older write first, then the one made meanwhile, each once on the new connection.
        #expect(f.fake.receivedWrites.map(\.id) == [first, first, second])
        f.fake.tell(.written(id: first, seq: 1))
        f.fake.tell(.written(id: second, seq: 2))
        _ = await (one.value, two.value)
        #expect(f.fake.appliedWrites == [Data("1".utf8), Data("2".utf8)])
    }

    @Test func anAnswerIsReadPastLinesNobodyHasTakenUpToAHardBound() async throws {
        var limits = BrokerTransport.Limits.patient
        limits.maxQueuedLines = 1
        limits.hardQueuedLines = 3
        let f = try F()
        defer { f.cleanUp() }
        let (transport, events) = try await f.attached(limits: limits)
        for index in 1...3 { f.fake.emit("line \(index)") }
        // The reader is behind: one line waits, one is in hand, one is not read from the socket.
        #expect(await eventually { f.fake.unread == 1 })
        // The answer to a write comes behind those lines, and is read all the same.
        try await transport.write(F.answer)
        #expect(f.fake.unread == 0)
        #expect(await transport.position() == 0)

        // Up to the hard bound and no further: then the answer waits for the reader too.
        f.fake.holdWrites()
        let id = UUID()
        let write = Task { try? await transport.write(F.answer, id: id) }
        #expect(await eventually { f.fake.receivedWrites.count == 2 })
        for index in 4...7 { f.fake.emit("line \(index)") }
        f.fake.tell(.written(id: id, seq: 99))
        #expect(await eventually { f.fake.unread == 4 })
        for index in 1...7 { #expect(await events.next() == .line(Data("line \(index)".utf8))) }
        _ = await write.value
        #expect(f.fake.unread == 0)
    }

    // MARK: Detaching

    @Test func detachingBeforeOrWhileTheBrokerIsReachedEndsQuietly() async throws {
        // Before the start.
        let f = try F()
        defer { f.cleanUp() }
        let early = f.transport(.attach(sessionId: F.id))
        await early.detach()
        let nothing = EventReader(try early.start())
        #expect(await nothing.rest() == [])
        #expect(f.fake.connects == 0)

        // During the backoff: the first connect failed, so the one thing that sleeps is the wait before the next.
        f.fake.failConnects([.failed(errno: EMFILE)])
        let waiting = f.transport(.attach(sessionId: F.id))
        let events = EventReader(try waiting.start())
        #expect(await f.clock.waitForSleepers())
        await waiting.detach()
        f.clock.advance(by: .seconds(10))
        #expect(await events.rest() == [])
        #expect(await waiting.failure() == nil)
        #expect(await eventually { f.clock.sleepers == 0 })
        #expect(f.fake.connects == 1)

        // While the hello is not answered yet.
        let g = try F()
        defer { g.cleanUp() }
        g.fake.ignoreHellos(times: 1)
        let unanswered = g.transport(.attach(sessionId: F.id))
        let none = EventReader(try unanswered.start())
        #expect(await eventually { g.fake.hellos.count == 1 })
        await unanswered.detach()
        #expect(await none.rest() == [])
        #expect(g.fake.connects == 1)
    }

    @Test func detachingEndsAStopThatWaitsAndASecondDetachChangesNothing() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (transport, events) = try await f.attached()
        f.fake.ignoreStops()
        let stop = Task { await transport.stop(grace: .seconds(5)) }
        #expect(await eventually { f.fake.receivedStops == 1 })
        await transport.detach()
        await transport.detach()
        // The agent was not seen to exit: the stop cannot say how it ended.
        #expect(await stop.value == Self.crashed)
        #expect(await events.rest() == [])
        #expect(f.fake.isRunning)
    }

    @Test func detachingWhileAVanishedBrokersJournalIsReadOrDeliveredEndsQuietly() async throws {
        let exit = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")
        let disk = TransportReplay(records: (1...4).map { FakeBroker.rec(Int64($0), .agentToHost, "line \($0)") }, gaps: [], exit: exit)

        // While the journal is being read.
        let f = try F()
        defer { f.cleanUp() }
        let reading = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        let slow = f.transport(.attach(sessionId: F.id), journal: { _ in
            reading.withLock { $0 = true }
            release.wait()
            return disk
        })
        let none = EventReader(try slow.start())
        _ = await slow.replay()
        f.fake.vanish()
        #expect(await eventually { reading.withLock { $0 } })
        await slow.detach()
        release.signal()
        #expect(await none.rest() == [])

        // While its lines wait for a reader that is behind.
        let g = try F()
        defer { g.cleanUp() }
        g.fake.vanish()
        var limits = BrokerTransport.Limits.patient
        limits.maxQueuedLines = 1
        let behind = g.transport(.launch(g.args), limits: limits, journal: { _ in disk })
        let events = EventReader(try behind.start())
        #expect(await events.next() == .line(Data("line 1".utf8)))
        await behind.detach()
        // At most the one line that already waited. No exit: the session was let go, not ended.
        let rest = await events.rest()
        #expect(rest == [] || rest == [.line(Data("line 2".utf8))])
    }

    @Test func aWatchdogOfAnEarlierConnectionClosesNothing() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (stream, continuation) = AsyncStream<BrokerDegradation?>.makeStream()
        let attachment = BrokerAttachment(
            mode: .attach(sessionId: F.id), sessionId: F.id, socket: try f.paths.socket(F.id), folder: try f.paths.folder(F.id),
            launcher: f.launcher, connect: f.fake.connect, build: FakeBroker.build, clock: f.clock.clock, limits: .patient,
            journal: { _ in nil }, isLocked: { _ in false }, degradation: continuation,
            gaps: AsyncStream<ClosedRange<Int64>>.makeStream().continuation)
        #expect(attachment.begin())
        #expect(!attachment.begin())
        Task { await attachment.run() }
        _ = await attachment.replay()
        // The hello was answered, so its watchdog was called off; and there never was a connection 7.
        await attachment.expire(1)
        await attachment.expire(7)
        #expect(f.fake.hasHost)
        f.fake.emit("a")
        #expect(await attachment.next() == .line(Data("a".utf8)))
        await attachment.detach()
        var states = stream.makeAsyncIterator()
        #expect(await states.next() == .some(nil))
        #expect(await states.next() == nil)
    }

    @Test func detachingWhileTheLauncherOrTheConnectIsUnderWayStartsNothingMore() async throws {
        // The launcher is still running.
        let f = try F()
        defer { f.cleanUp() }
        let clock = f.clock.clock
        let slow = BrokerLauncher(paths: f.paths, runner: { _ in
            try? await clock.sleep(.seconds(1))
            return .success(BrokerStatus.ok)
        }, clock: clock)
        let launching = BrokerTransport(
            mode: .launch(f.args), paths: f.paths, launcher: slow, connect: f.fake.connect, build: FakeBroker.build, clock: clock, limits: .patient)
        let events = EventReader(try launching.start())
        #expect(await f.clock.waitForSleepers(2))
        await launching.detach()
        f.clock.advance(by: .seconds(1))
        #expect(await events.rest() == [])
        #expect(await eventually { f.clock.sleepers == 0 })
        #expect(f.fake.connects == 0)

        // The connect is still under way: what it opens is closed again, unused.
        let g = try F()
        defer { g.cleanUp() }
        let fake = g.fake
        let connecting = BrokerTransport(
            mode: .attach(sessionId: F.id), paths: g.paths, launcher: g.launcher,
            connect: { socket async throws(BrokerConnectFailure) in
                try? await clock.sleep(.seconds(1))
                return try await fake.connect(socket)
            }, build: FakeBroker.build, clock: clock, limits: .patient)
        let none = EventReader(try connecting.start())
        #expect(await f.clock.waitForSleepers())
        await connecting.detach()
        f.clock.advance(by: .seconds(1))
        #expect(await none.rest() == [])
        #expect(await eventually { g.fake.connects == 1 })
        #expect(g.fake.hellos.isEmpty)
    }
}

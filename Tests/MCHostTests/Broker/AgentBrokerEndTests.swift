import Darwin
import Foundation
import Testing
@testable import MCHost

/// How a broker ends when the journal or `meta.json` refuses, and how a replay is paced.
@Suite struct AgentBrokerEndTests {
    private static func requested(lost: Int) -> AgentExit {
        AgentExit(status: nil, signal: SIGTERM, reason: .requested, stderrTail: "", lost: lost)
    }

    @Test func linesGivenUpAtAFullJournalAreCountedInAnExitThatIsStillJournaled() async throws {
        // Two 100-byte lines fill the journal; the exit is written even at the cap.
        let b = try BrokerFixture(limits: JournalLimits(segmentBytes: 256, essentialBytes: 512))
        let line = String(repeating: "x", count: 100)
        let (host, _) = try await b.attachHost(afterSeq: nil)
        for _ in 1...4 { b.agent.emit(line) }
        #expect(await host.next(3) == [
            .record(b.rec(1, .agentToHost, line)), .record(b.rec(2, .agentToHost, line)), .degraded(reason: .journalFull),
        ])
        #expect(await b.clock.waitForSleepers())
        await b.broker.terminate()
        // Ten tries for the third line; the fourth gets one. Then the exit goes in.
        #expect(await b.ticksUntilTheEnd() == 10)
        let exit = Self.requested(lost: 2)
        #expect(await host.next(2) == [.recovered, .exited(exit, seq: 3)])
        // The journal is final, and says that it does not hold everything: so does the status.
        #expect(await b.runResult == BrokerStatus.journalFailed)
        let journal = try #require(JournalReader.read(directory: b.folder, limits: .init()))
        #expect(journal.exit == exit)
        #expect(journal.exit?.lost == 2)
        #expect(journal.records.map(\.seq) == [1, 2])
        #expect(b.meta?.final == true)
        b.cleanUp()
    }

    @Test func theBrokerLeavesOnlyWhenAReplayThatIsUnderWayIsThrough() async throws {
        let b = try BrokerFixture()
        b.agent.emit("a")
        #expect(await b.journaled(1))
        let (host, reply) = await b.hello(pid: 100, congested: true)
        #expect(await eventually { host.drainWaiters == 1 })
        b.agent.exit(0)
        #expect(await eventually { await b.broker.hasExit })
        try await Task.sleep(for: .milliseconds(20))
        #expect(await b.broker.result == nil)
        #expect(host.all == [reply])
        host.setCongested(false)
        #expect(await b.runResult == BrokerStatus.ok)
        // Everything was queued for the host before the broker left: the record, then the exit.
        #expect(host.all == [reply, .record(b.rec(1, .agentToHost, "a")), .exited(AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: ""), seq: 2)])
        b.cleanUp()
    }

    @Test func tooMuchHeldBackBehindAReplayClosesTheHost() async throws {
        let b = try BrokerFixture(brokerLimits: .init(maxHeldMessages: 2))
        b.agent.emit("a")
        #expect(await b.journaled(1))
        let (host, _) = await b.hello(pid: 100, congested: true)
        #expect(await eventually { host.drainWaiters == 1 })
        for _ in 1...2 { #expect(await b.broker.handle(.ping, from: host.peer) == [.pong]) }
        #expect(!host.isClosed)
        _ = await b.broker.handle(.ping, from: host.peer)
        #expect(host.isClosed)
        #expect(await !b.broker.isAttached)
        // It got its welcome and nothing else; the agent runs on and the next host gets everything.
        #expect(host.all.count == 1)
        let (next, _) = try await b.attachHost(afterSeq: nil, pid: 101)
        #expect(await next.next(1) == [.record(b.rec(1, .agentToHost, "a"))])
        await b.shutDown()
    }

    @Test func whileTheAgentRunsAFullDiskIsWaitedOutWithoutEnd() async throws {
        let b = try BrokerFixture()
        b.files.faulty.failAppends(with: ENOSPC)
        b.agent.emit("x")
        for _ in 1...25 {
            #expect(await b.clock.waitForSleepers())
            b.clock.advance(by: .seconds(1))
        }
        #expect(await b.clock.waitForSleepers())
        #expect(await b.broker.result == nil)
        b.files.faulty.failAppends(with: nil)
        b.clock.advance(by: .seconds(1))
        #expect(await b.journaled(1))
        await b.shutDown()
    }

    @Test func aStoppedAgentIsNotHeldByAFullDiskForMoreThanTenTries() async throws {
        let b = try BrokerFixture()
        let (host, _) = try await b.attachHost(afterSeq: nil)
        b.files.faulty.failAppends(with: ENOSPC)
        b.agent.emit("x")
        #expect(await host.next(1) == [.degraded(reason: .diskFull)])
        #expect(await b.clock.waitForSleepers())
        await b.broker.terminate()
        // Ten more tries for the line, then nothing is waited for: the exit gets one try.
        #expect(await b.ticksUntilTheEnd() == 10)
        #expect(await b.runResult == BrokerStatus.journalFailed)
        // The host is told the exit with the number it would have had and the line that was
        // given up, and nothing is called final.
        #expect(await host.next(1) == [.exited(Self.requested(lost: 1), seq: 1)])
        #expect(b.meta?.final == false)
        #expect(JournalReader.read(directory: b.folder, limits: .init())?.exit == nil)
        b.cleanUp()
    }

    @Test func aFailureThatWillNotPassEndsTheWaitAtOnce() async throws {
        let b = try BrokerFixture()
        let (host, _) = try await b.attachHost(afterSeq: nil)
        b.files.faulty.failAppends(with: EIO)
        b.agent.emit("x")
        // Once the journal is given up, what still comes is tried once and not waited for.
        b.agent.emit(.oversizedLine(bytes: 9 << 20))
        b.agent.emit("y")
        #expect(await host.next(1) == [.degraded(reason: .unknown)])
        #expect(await b.clock.waitForSleepers())
        await b.broker.terminate()
        #expect(await b.ticksUntilTheEnd() == 1)
        #expect(await b.runResult == BrokerStatus.journalFailed)
        #expect(await host.next(1) == [.exited(Self.requested(lost: 3), seq: 1)])
        b.cleanUp()
    }

    @Test func anExitTheJournalRefusesIsTriedTenTimes() async throws {
        let b = try BrokerFixture()
        let (host, _) = try await b.attachHost(afterSeq: nil)
        b.agent.emit("a")
        _ = await host.next(1)
        b.files.faulty.failAppends(with: ENOSPC)
        b.agent.exit(3)
        // Ten tries are nine waits.
        #expect(await b.ticksUntilTheEnd() == 9)
        #expect(await b.runResult == BrokerStatus.journalFailed)
        let exit = AgentExit(status: 3, signal: nil, reason: .endOfStream, stderrTail: "")
        #expect(await host.next(2) == [.degraded(reason: .diskFull), .exited(exit, seq: 2)])
        b.cleanUp()
    }

    @Test func anExitThatIsJournaledOnALaterTryEndsTheBrokerNormally() async throws {
        let b = try BrokerFixture()
        let (host, _) = try await b.attachHost(afterSeq: nil)
        b.files.faulty.failAppends(with: ENOSPC)
        b.agent.exit(0)
        #expect(await host.next(1) == [.degraded(reason: .diskFull)])
        for _ in 1...3 {
            #expect(await b.clock.waitForSleepers())
            b.clock.advance(by: .seconds(1))
        }
        #expect(await b.clock.waitForSleepers())
        b.files.faulty.failAppends(with: nil)
        b.clock.advance(by: .seconds(1))
        #expect(await b.runResult == BrokerStatus.ok)
        #expect(await host.next(2) == [.recovered, .exited(AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: ""), seq: 1)])
        #expect(b.meta?.final == true)
        b.cleanUp()
    }

    @Test func sigtermBeforeTheAgentStartsMeansItNeverStarts() async throws {
        let b = try BrokerFixture(runs: false)
        await b.broker.terminate()
        #expect(await b.broker.run() == BrokerStatus.ok)
        #expect(b.agent.startCalls == 0)
        #expect(await b.broker.ready() == BrokerStatus.ok)
        #expect(JournalReader.read(directory: b.folder, limits: .init())?.exit == AgentExit(status: nil, signal: nil, reason: .requested, stderrTail: ""))
        #expect(b.meta?.final == true)
        #expect(b.meta?.agent == nil)
        b.cleanUp()
    }

    // MARK: meta.json

    @Test func aBrokerThatCannotWriteItsMetaStartsNoAgent() async throws {
        let b = try BrokerFixture(runs: false)
        try b.blockMeta()
        #expect(await b.broker.run() == BrokerStatus.unusable)
        #expect(b.agent.startCalls == 0)
        #expect(await b.broker.lastSeq == 0)
        b.cleanUp()
    }

    @Test func theFirstMetaIsThereBeforeTheAgentAndNamesNoAgent() async throws {
        let agent = ScriptedAgent()
        agent.holdIdentity()
        let b = try BrokerFixture(agent: agent)
        #expect(await eventually { agent.startCalls == 1 })
        let first = try #require(b.meta)
        #expect(first.agent == nil)
        #expect(!first.final)
        #expect(first.broker.pid == getpid())
        agent.releaseIdentity()
        #expect(await eventually { b.meta?.agent == ScriptedAgent.identity })
        await b.shutDown()
    }

    @Test func aLaterMetaWriteThatFailsIsTriedAgainOnTheTick() async throws {
        let agent = ScriptedAgent()
        agent.holdIdentity()
        let b = try BrokerFixture(agent: agent)
        #expect(await eventually { agent.startCalls == 1 })
        try b.blockMeta()
        agent.releaseIdentity()
        // It fails now, and again on the next tick.
        #expect(await b.clock.waitForSleepers())
        b.clock.advance(by: .seconds(1))
        #expect(await b.clock.waitForSleepers())
        #expect(b.meta?.agent == nil)
        b.unblockMeta()
        b.clock.advance(by: .seconds(1))
        #expect(await eventually { b.meta?.agent == ScriptedAgent.identity })
        #expect(b.clock.sleepers == 0)
        // The agent ran through all of it.
        b.agent.emit("a")
        #expect(await b.journaled(1))
        await b.shutDown()
    }

    @Test func theFinalMetaIsTriedTenMoreTimesAndTheJournalStaysTheTruth() async throws {
        let b = try BrokerFixture()
        #expect(await eventually { b.meta?.agent == ScriptedAgent.identity })
        let (host, _) = try await b.attachHost(afterSeq: nil)
        try b.blockMeta()
        b.agent.exit(0)
        #expect(await eventually { await b.broker.hasExit })
        #expect(await b.ticksUntilTheEnd() == 10)
        #expect(await b.runResult == BrokerStatus.ok)
        // The file on disk is the one that named the agent; the journal has the exit and the host was told.
        #expect(b.meta?.final == false)
        #expect(await host.next(1).first?.isExit == true)
        #expect(JournalReader.read(directory: b.folder, limits: .init())?.exit?.status == 0)
        b.cleanUp()
    }

    /// Z0 M-2: no host attaches to an agent that `meta.json` does not name, so a broker that
    /// dies in between leaves an agent nothing was given; one that cannot name it stops it.
    @Test func anAgentThatCannotBeNamedIsStoppedBeforeAnyHostHasIt() async throws {
        let agent = ScriptedAgent()
        agent.holdIdentity()
        let b = try BrokerFixture(agent: agent)
        #expect(await eventually { agent.startCalls == 1 })
        try b.blockMeta()
        let waiting = Task { await b.broker.ready() }
        agent.releaseIdentity()
        // Ten more tries to name it, then ten for the final file, which is blocked too.
        #expect(await b.ticksUntilTheEnd() == 20)
        #expect(await waiting.value == BrokerStatus.unusable)
        #expect(await b.runResult == BrokerStatus.unusable)
        #expect(agent.stops == [.zero])
        #expect(b.meta?.agent == nil)
        #expect(JournalReader.read(directory: b.folder, limits: .init())?.exit?.reason == .requested)
        b.cleanUp()
    }

    @Test func anAgentStoppedWhileItIsBeingNamedIsNotNamed() async throws {
        let agent = ScriptedAgent()
        agent.holdIdentity()
        let b = try BrokerFixture(agent: agent)
        #expect(await eventually { agent.startCalls == 1 })
        try b.blockMeta()
        agent.releaseIdentity()
        #expect(await b.clock.waitForSleepers())
        await b.broker.terminate()
        // One tick ends the naming; ten more are the final file's.
        #expect(await b.ticksUntilTheEnd() == 11)
        #expect(await b.runResult == BrokerStatus.unusable)
        #expect(agent.stops == [.seconds(5), .zero])
        b.cleanUp()
    }

    @Test func theFinalMetaIsWrittenOnceItCanBe() async throws {
        let b = try BrokerFixture()
        b.agent.emit("a")
        #expect(await b.journaled(1))
        try b.blockMeta()
        b.agent.exit(0)
        #expect(await b.clock.waitForSleepers())
        b.clock.advance(by: .seconds(1))
        #expect(await b.clock.waitForSleepers())
        b.unblockMeta()
        b.clock.advance(by: .seconds(1))
        #expect(await b.runResult == BrokerStatus.ok)
        #expect(b.meta?.final == true)
        b.cleanUp()
    }

    // MARK: Replay

    @Test func aReplayWaitsForTheHostAndLiveMessagesFollowIt() async throws {
        let b = try BrokerFixture()
        for line in ["a", "b", "c"] { b.agent.emit(line) }
        #expect(await b.journaled(3))
        let (host, reply) = await b.hello(pid: 100, congested: true)
        #expect(reply.isWelcome)
        #expect(await eventually { host.drainWaiters == 1 })
        // The line the broker was already waiting for is journaled and held back, like the
        // pong. Then the agent is not read until the replay is through.
        b.agent.emit("d")
        #expect(await b.journaled(4))
        #expect(await b.broker.handle(.ping, from: host.peer) == [.pong])
        b.agent.emit("e")
        #expect(await eventually { await !b.broker.isReadingAgent })
        try await Task.sleep(for: .milliseconds(20))
        #expect(host.all.count == 1)
        #expect(await b.broker.lastSeq == 4)
        host.setCongested(false)
        #expect(await host.next(7) == [
            reply, .record(b.rec(1, .agentToHost, "a")), .record(b.rec(2, .agentToHost, "b")), .record(b.rec(3, .agentToHost, "c")),
            .record(b.rec(4, .agentToHost, "d")), .pong, .record(b.rec(5, .agentToHost, "e")),
        ])
        await b.shutDown()
    }

    @Test func aReplayStopsWhenItsHostLeavesAndTheNextHostGetsEverything() async throws {
        let b = try BrokerFixture()
        for line in ["a", "b"] { b.agent.emit(line) }
        #expect(await b.journaled(2))
        let (slow, _) = await b.hello(pid: 100, congested: true)
        #expect(await eventually { slow.drainWaiters == 1 })
        #expect(await b.broker.handle(.ping, from: slow.peer) == [.pong])
        await b.broker.detach(slow.peer)
        slow.close()
        let (next, _) = try await b.attachHost(afterSeq: nil, pid: 101)
        #expect(await next.next(2) == [.record(b.rec(1, .agentToHost, "a")), .record(b.rec(2, .agentToHost, "b"))])
        // The one that left got its welcome and nothing after it; its pong did not go to the next host.
        #expect(slow.all.count == 1)
        b.agent.emit("c")
        #expect(await next.next(1) == [.record(b.rec(3, .agentToHost, "c"))])
        #expect(next.all.count == 4)
        await b.shutDown()
    }

    @Test func aHostThatTakesOverEndsTheReplayOfTheOneBeforeIt() async throws {
        let b = try BrokerFixture()
        b.agent.emit("a")
        #expect(await b.journaled(1))
        let (gone, _) = await b.hello(pid: 100, congested: true)
        #expect(await eventually { gone.drainWaiters == 1 })
        b.alive.remove(100)
        let (next, _) = try await b.attachHost(afterSeq: nil, pid: 101)
        #expect(gone.isClosed)
        #expect(await next.next(1) == [.record(b.rec(1, .agentToHost, "a"))])
        #expect(gone.all.count == 1)
        await b.shutDown()
    }

    @Test func closingTheInputTwiceClosesItOnce() async throws {
        let b = try BrokerFixture()
        let (host, _) = try await b.attachHost(afterSeq: nil)
        #expect(await b.broker.handle(.closeInput, from: host.peer) == [])
        #expect(await b.broker.handle(.closeInput, from: host.peer) == [])
        #expect(await eventually { b.agent.closeCalls == 1 })
        try await Task.sleep(for: .milliseconds(20))
        #expect(b.agent.closeCalls == 1)
        await b.shutDown()
    }
}

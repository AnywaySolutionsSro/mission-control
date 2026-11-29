import Darwin
import Foundation
import Testing
@testable import MCHost

/// The host's side of a broker: who may attach, writes, stops and the power assertion.
@Suite struct AgentBrokerHostTests {
    @Test func aRetriedWriteReachesTheAgentOnce() async throws {
        let b = try BrokerFixture()
        let (host, _) = try await b.attachHost(afterSeq: nil)
        b.agent.emit("ask")
        _ = await host.next(1)
        let id = UUID()
        #expect(await b.send(.write(id: id, line: BrokerFixture.answer), from: host) == [.written(id: id, seq: 2)])
        #expect(await b.send(.write(id: id, line: BrokerFixture.answer), from: host) == [.written(id: id, seq: 2)])
        #expect(b.agent.stdin == [BrokerFixture.answer])
        #expect(await b.broker.lastSeq == 2)
        // The attached host is not sent its own line back; a later one finds it in the replay, once.
        #expect(host.all.count == 4)
        await b.broker.detach(host.peer)
        let (later, _) = try await b.attachHost(afterSeq: nil, pid: 101)
        #expect(await later.next(2) == [
            .record(b.rec(1, .agentToHost, "ask")), .record(b.rec(2, .hostToAgent, BrokerFixture.answerText, id: id)),
        ])
        await b.shutDown()
    }

    @Test func aWriteRepeatedWhileItIsOnItsWayGetsOneAnswer() async throws {
        let b = try BrokerFixture()
        let (host, _) = try await b.attachHost(afterSeq: nil)
        b.agent.holdWrites()
        let id = UUID()
        #expect(await b.broker.handle(.write(id: id, line: BrokerFixture.answer), from: host.peer) == [])
        #expect(await eventually { b.agent.writeAttempts == 1 })
        #expect(await b.broker.handle(.write(id: id, line: BrokerFixture.answer), from: host.peer) == [])
        // An agent that does not read never holds up a ping or a stop.
        #expect(await b.broker.handle(.ping, from: host.peer) == [.pong])
        b.agent.releaseWrites()
        #expect(await host.next(2) == [.pong, .written(id: id, seq: 1)])
        #expect(b.agent.stdin == [BrokerFixture.answer])
        #expect(host.all.count == 3)
        await b.shutDown()
    }

    @Test func aWriteThatCannotBeJournaledIsRefusedNotSent() async throws {
        let b = try BrokerFixture()
        let (host, _) = try await b.attachHost(afterSeq: nil)
        let id = UUID()
        b.files.faulty.failAppends(with: ENOSPC)
        #expect(await b.send(.write(id: id, line: BrokerFixture.answer), from: host) == [.refused(id: id, reason: "disk full")])
        b.files.faulty.failAppends(with: EIO)
        #expect(await b.send(.write(id: id, line: BrokerFixture.answer), from: host) == [.refused(id: id, reason: "journal unavailable")])
        #expect(b.agent.stdin.isEmpty)
        #expect(b.agent.writeAttempts == 0)
        // Nothing remembers a refusal: the same id goes through once the disk has room.
        b.files.faulty.failAppends(with: nil)
        #expect(await b.send(.write(id: id, line: BrokerFixture.answer), from: host) == [.written(id: id, seq: 1)])
        #expect(b.agent.stdin == [BrokerFixture.answer])
        await b.shutDown()
    }

    @Test func aLineWithANewlineIsRefusedBeforeItIsJournaled() async throws {
        let b = try BrokerFixture()
        let (host, _) = try await b.attachHost(afterSeq: nil)
        let id = UUID()
        #expect(await b.send(.write(id: id, line: Data("one\ntwo".utf8)), from: host) == [.refused(id: id, reason: "invalid line")])
        #expect(await b.broker.lastSeq == 0)
        #expect(b.agent.writeAttempts == 0)
        await b.shutDown()
    }

    @Test func writesStopWaitingForAnAgentThatDoesNotRead() async throws {
        let counted = try BrokerFixture(brokerLimits: .init(maxQueuedWrites: 1))
        let bytes = try BrokerFixture(brokerLimits: .init(maxQueuedWriteBytes: 25))
        for b in [counted, bytes] {
            let (host, _) = try await b.attachHost(afterSeq: nil)
            b.agent.holdWrites()
            let ids = [UUID(), UUID(), UUID()]
            let line = Data(repeating: 120, count: 10)
            #expect(await b.broker.handle(.write(id: ids[0], line: line), from: host.peer) == [])
            #expect(await eventually { b.agent.writeAttempts == 1 })
            #expect(await b.broker.handle(.write(id: ids[1], line: line), from: host.peer) == [])
            // Refused before it is journaled: the journal holds two writes.
            #expect(await b.broker.handle(.write(id: ids[2], line: line), from: host.peer) == [.refused(id: ids[2], reason: "agent not reading")])
            #expect(await b.broker.lastSeq == 2)
            b.agent.releaseWrites()
            #expect(await host.next(3) == [
                .refused(id: ids[2], reason: "agent not reading"), .written(id: ids[0], seq: 1), .written(id: ids[1], seq: 2),
            ])
            // Once the agent reads again there is room.
            #expect(await b.send(.write(id: ids[2], line: line), from: host) == [.written(id: ids[2], seq: 3)])
            await b.shutDown()
        }
    }

    @Test func closingTheInputComesAfterTheWritesBeforeItAndRefusesTheOnesAfter() async throws {
        let b = try BrokerFixture()
        let (host, _) = try await b.attachHost(afterSeq: nil)
        b.agent.holdWrites()
        let first = UUID()
        #expect(await b.broker.handle(.write(id: first, line: BrokerFixture.answer), from: host.peer) == [])
        #expect(await b.broker.handle(.closeInput, from: host.peer) == [])
        #expect(b.agent.closeCalls == 0)
        b.agent.releaseWrites()
        #expect(await host.next(1) == [.written(id: first, seq: 1)])
        #expect(await eventually { b.agent.closeCalls == 1 })
        let late = UUID()
        #expect(await b.send(.write(id: late, line: BrokerFixture.answer), from: host) == [.refused(id: late, reason: "agent input closed")])
        #expect(b.agent.stdin == [BrokerFixture.answer])
        #expect(await b.broker.lastSeq == 1)
        await b.shutDown()
    }

    @Test func aWriteTheAgentNeverTookIsRefusedAndStaysRefused() async throws {
        let b = try BrokerFixture()
        let (host, _) = try await b.attachHost(afterSeq: nil)
        b.agent.holdWrites()
        b.agent.failWrites(with: .writeFailed(errno: EPIPE))
        let ids = [UUID(), UUID()]
        #expect(await b.broker.handle(.write(id: ids[0], line: BrokerFixture.answer), from: host.peer) == [])
        #expect(await b.broker.handle(.write(id: ids[1], line: BrokerFixture.answer), from: host.peer) == [])
        b.agent.releaseWrites()
        #expect(await host.next(2) == [.refused(id: ids[0], reason: "not delivered"), .refused(id: ids[1], reason: "not delivered")])
        // The agent's stdin is gone: the second line was not even tried.
        #expect(b.agent.writeAttempts == 1)
        #expect(b.agent.stdin.isEmpty)
        // Both are journaled, so a repeat must not be answered with "written".
        #expect(await b.broker.lastSeq == 2)
        #expect(await b.send(.write(id: ids[0], line: BrokerFixture.answer), from: host) == [.refused(id: ids[0], reason: "not delivered")])
        let late = UUID()
        #expect(await b.send(.write(id: late, line: BrokerFixture.answer), from: host) == [.refused(id: late, reason: "agent input closed")])
        #expect(await b.broker.lastSeq == 2)
        await b.shutDown()
    }

    @Test func onlyOneHostAttachesUnlessTheFirstIsGone() async throws {
        let b = try BrokerFixture()
        let (first, _) = try await b.attachHost(afterSeq: nil, pid: 100)
        let refused = await b.hello(pid: 200)
        #expect(refused.reply == .busy)
        #expect(refused.host.all == [.busy])
        #expect(!first.isClosed)
        b.alive.remove(100)
        let (second, reply) = await b.hello(pid: 200)
        #expect(reply.isWelcome)
        #expect(first.isClosed)
        // What the first one still sends is not heard.
        #expect(await b.broker.handle(.ping, from: first.peer) == [])
        #expect(await b.broker.handle(.write(id: UUID(), line: BrokerFixture.answer), from: first.peer) == [])
        #expect(await b.broker.lastSeq == 0)
        #expect(await b.broker.handle(.ping, from: second.peer) == [.pong])
        // Its connection ending later does not detach the host that took over.
        await b.broker.detach(first.peer)
        #expect(await b.hello(pid: 300).reply == .busy)

        // A host whose process cannot be named is never taken for gone.
        await b.broker.detach(second.peer)
        _ = try await b.attachHost(afterSeq: nil, pid: nil)
        #expect(await b.hello(pid: 300).reply == .busy)
        await b.shutDown()
    }

    @Test func anOlderOrNewerHostIsToldWhatIsSupported() async throws {
        let b = try BrokerFixture()
        #expect(await b.hello(protocols: [2, 3]).reply == .unsupported(protocols: [1]))
        #expect(await b.hello(protocols: []).reply == .unsupported(protocols: [1]))
        let stranger = FakeHost(pid: 400)
        #expect(await b.broker.attach(stranger.peer, hello: .ping) == .unsupported(protocols: [1]))
        #expect(stranger.all == [.unsupported(protocols: [1])])
        // None of them is attached.
        #expect(await !b.broker.isAttached)
        let (host, reply) = await b.hello(protocols: [0, 1, 9])
        #expect(reply.isWelcome)
        // A second hello and a later build's message change nothing.
        #expect(await b.broker.handle(.hello(protocols: [1], build: "x", afterSeq: nil), from: host.peer) == [])
        #expect(await b.broker.handle(.unknown, from: host.peer) == [])
        #expect(host.all.count == 1)
        await b.shutDown()
    }

    @Test func aHostCanStopTheAgentAndAskAgainWithLessPatience() async throws {
        let b = try BrokerFixture()
        b.agent.ignoreStops()
        let (host, _) = try await b.attachHost(afterSeq: nil)
        #expect(await b.broker.handle(.stop(graceMs: 5_000), from: host.peer) == [])
        #expect(await eventually { b.agent.stops == [.seconds(5)] })
        _ = await b.broker.handle(.stop(graceMs: 5_000), from: host.peer)
        _ = await b.broker.handle(.stop(graceMs: 9_000), from: host.peer)
        _ = await b.broker.handle(.stop(graceMs: 0), from: host.peer)
        #expect(await eventually { b.agent.stops == [.seconds(5), .zero] })
        // SIGTERM asks for no more than is already under way.
        await b.broker.terminate()
        #expect(b.agent.stopCalls == 2)
        await b.shutDown()
    }

    @Test func itHoldsThePowerAssertionOnlyWhileUnattendedAndActive() async throws {
        let b = try BrokerFixture(keepAwake: true)
        #expect(b.power.held == 0)
        b.agent.emit("a")
        #expect(await eventually { b.power.held == 1 })
        #expect(await b.clock.waitForSleepers())
        b.clock.advance(by: .seconds(60))
        b.agent.emit("b")
        #expect(await b.journaled(2))
        // 121 s after the first line, 61 s after the second: still active.
        b.clock.advance(by: .seconds(61))
        #expect(await b.clock.waitForSleepers())
        #expect(b.power.held == 1)
        b.clock.advance(by: .seconds(60))
        #expect(await eventually { b.power.held == 0 })

        b.agent.emit("c")
        #expect(await eventually { b.power.held == 1 })
        // With a host attached the app keeps the Mac awake itself.
        let (host, _) = try await b.attachHost(afterSeq: 3)
        #expect(b.power.held == 0)
        b.agent.emit("d")
        _ = await host.next(1)
        #expect(b.power.held == 0)
        // The host leaves while the agent is at work.
        await b.broker.detach(host.peer)
        #expect(b.power.held == 1)
        b.agent.exit(0)
        _ = await b.runResult
        #expect(b.power.held == 0)
        #expect(b.power.created == 3)
        b.cleanUp()
    }

    @Test func itNeverHoldsTheAssertionWhenTheUserHasKeepAwakeOff() async throws {
        let b = try BrokerFixture(keepAwake: false)
        b.agent.emit("a")
        #expect(await b.journaled(1))
        #expect(b.power.created == 0)
        #expect(b.clock.sleepers == 0)
        await b.shutDown()
    }

    @Test func anAssertionThatMacOSRefusesIsAskedForAgain() async throws {
        let b = try BrokerFixture(keepAwake: true)
        b.power.refuse(true)
        b.agent.emit("a")
        #expect(await b.journaled(1))
        #expect(b.power.held == 0)
        b.power.refuse(false)
        b.agent.emit("b")
        #expect(await eventually { b.power.held == 1 })
        await b.shutDown()
        #expect(b.power.held == 0)
    }
}

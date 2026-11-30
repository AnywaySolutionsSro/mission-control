import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The collection of a dead broker's journal (`HostEngine.collect`): one at a time per
/// session, and what is left when its folder cannot be deleted.
@Suite(.timeLimit(.minutes(1)))
struct CollectEdgeTests {
    @Test func aSecondCollectionWaitsForTheOneUnderWayAndReadsNothing() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let id = try await rig.startSession(on: host)
        let session = try #require(try rig.store.sessions().first { $0.id == id })
        await host.engine.markCollecting(id)
        let made = rig.agents.all.count
        let waiting = Task { await host.engine.collect(session) }
        #expect(await eventually { await host.engine.collectWaiterCount(id) == 1 })
        await host.engine.finishCollect(id)
        await waiting.value
        // The waiter read no journal of its own.
        #expect(rig.agents.all.count == made)
        #expect(rig.status(id) == .interrupted)
        // Over: another end, or a wait for it, does nothing and waits for nothing.
        await host.engine.finishCollect(id)
        #expect(await host.engine.collected(id))
        #expect(rig.lines.all.filter { $0.contains("collected the journal of session \(id)") }.count == 1)
    }

    @Test func aFolderThatCannotBeDeletedIsLeftToHousekeeping() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        rig.agents.prepare = { stub in
            stub.replay = [.ready(DurableRig.ready), .row(1)]
            stub.endsAfterReplay = true
        }
        rig.brokers.entries = [.dead(sessionId: id, meta: FakeBrokers.meta(id), replay: nil, agentAlive: nil)]
        rig.brokers.removesFolders = false
        let second = try await rig.host()
        #expect(rig.status(id) == .interrupted)
        #expect(rig.brokers.removed == [id])
        #expect(rig.lines.contains("the broker folder of session \(id) could not be deleted"))
        #expect(await second.engine.isBrokerOnly(id))
    }

    @Test func aLateTimerForARestoreThatSettledDoesNothing() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        await host.engine.stopWaitingForSettle(of: DriveScripts.sessionId(9))
        #expect(!rig.lines.contains("is not settled yet"))
    }

    /// The same for a collection: its waiters were woken when it ended, so the limit's timer
    /// finds none to let go of.
    @Test func aLateTimerForACollectionThatEndedDoesNothing() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        await host.engine.stopWaitingForCollection(DriveScripts.sessionId(9), waiter: UUID())
        #expect(!rig.lines.contains("is still being read"))
    }

    /// Only the collection's own driver ends it: an older driver's end finishes nothing.
    @Test func anOlderDriversEndFinishesNoCollection() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let id = try await rig.startSession(on: host)
        await host.engine.markCollecting(id)
        await host.engine.useCollector(id, generation: 7)
        await host.engine.eventsEnded(of: id, generation: 6)
        #expect(await host.engine.isCollecting(id))
        #expect(!rig.lines.contains("collected the journal of session \(id)"))
        await host.engine.eventsEnded(of: id, generation: 7)
        #expect(await !host.engine.isCollecting(id))
    }

    /// A dead broker found for a session the store no longer has: nothing is collected, no
    /// agent is held for it, and an end of it is done.
    @Test func aDeadBrokerOfASessionGoneFromTheStoreHoldsNoAgent() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let gone = DriveScripts.sessionId(9)
        rig.brokers.entries = [.dead(sessionId: gone, meta: FakeBrokers.meta(gone), replay: nil, agentAlive: nil)]
        let made = rig.agents.all.count
        #expect(await !host.engine.hasBrokeredAgent(gone))
        await host.engine.markUnreachable(gone)
        #expect(await host.engine.stopColdAgent(of: gone))
        #expect(await !host.engine.isCollecting(gone))
        #expect(rig.agents.all.count == made)
    }

    /// A launch that finds a dead broker whose journal is still being read waits for it at
    /// most the limit, then is refused: no agent starts beside the collection.
    @Test func aLaunchBesideACollectionThatDoesNotEndIsRefused() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host(collectLimit: .milliseconds(50))
        let id = try await rig.startSession(on: host)
        let session = try #require(try rig.store.sessions().first { $0.id == id })
        rig.brokers.entries = [.dead(sessionId: id, meta: FakeBrokers.meta(id), replay: nil, agentAlive: nil)]
        await host.engine.markCollecting(id)
        await host.engine.markUnreachable(id)
        let made = rig.agents.all.count
        var refusal: AgentFailure?
        do throws(AgentFailure) {
            _ = try await host.engine.spawn(session, use: .launch)
        } catch {
            refusal = error
        }
        #expect(refusal == .refused(HostEngine.collectingCode))
        #expect(rig.agents.all.count == made)
        await host.engine.finishCollect(id)
    }
}

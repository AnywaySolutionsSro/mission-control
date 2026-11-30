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
}

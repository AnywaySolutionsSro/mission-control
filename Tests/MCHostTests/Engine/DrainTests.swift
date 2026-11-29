import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// I6: an incompatible broker is drained (spec §6a.2 step 3): `SIGTERM` by verified
/// identity, wait for it to let go of its folder, then read it as a dead one.
@Suite(.timeLimit(.minutes(1)))
struct DrainTests {
    /// A first host's session whose broker the second host finds `incompatible`.
    private func incompatible(_ rig: DurableRig, after: BrokerScan? = nil) async throws -> (DurableRig.Host, String) {
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        rig.brokers.hold(id)
        rig.brokers.entries = [.incompatible(sessionId: id, meta: FakeBrokers.meta(id))]
        rig.brokers.afterDrain[id] = after ?? .dead(sessionId: id, meta: FakeBrokers.meta(id), replay: nil, agentAlive: DurableRig.agent)
        rig.agents.prepare = { stub in
            stub.replay = [.ready(DurableRig.ready), .row(1)]
            stub.endsAfterReplay = true
        }
        return (try await rig.host(), id)
    }

    @Test func anIncompatibleBrokerIsDrainedAndTheSessionResumesUnderANewOne() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let (second, id) = try await incompatible(rig)
        #expect(rig.brokers.terminated == [DurableRig.broker])
        #expect(rig.status(id) == .interrupted)
        #expect(rig.killed.all == ["\(DurableRig.agent.pgid):\(SIGKILL)"])
        #expect(rig.brokers.removed == [id])
        #expect(await rig.timelineIds(id, on: second).contains("row-1"))
        rig.brokers.entries = []
        #expect(await second.engine.handle(.resumeSession(sessionId: id)) == [])
        #expect(rig.brokers.transports.last?.use == .launch)
    }

    @Test func aBrokerThatIsNotTheProcessItNamesIsLeftAlone() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        rig.brokers.terminates = false
        let (second, id) = try await incompatible(rig)
        #expect(rig.status(id) == .interrupted)
        #expect(rig.brokers.removed.isEmpty)
        #expect(rig.killed.all.isEmpty)
        #expect(rig.lines.contains("is not the process it says"))
        #expect(await second.engine.handle(.resumeSession(sessionId: id)) != [])
    }

    @Test func aBrokerThatDoesNotEndInTimeIsLeftAlone() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        rig.brokers.endsOnTerm = false
        let (_, id) = try await incompatible(rig)
        #expect(rig.brokers.terminated == [DurableRig.broker])
        #expect(rig.lines.contains("did not end in time"))
        #expect(rig.brokers.removed.isEmpty)
        #expect(rig.status(id) == .interrupted)
    }

    @Test func aDrainedBrokerThatIsNotFoundDeadIsLeftAlone() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let (_, id) = try await incompatible(rig, after: .unreachable(sessionId: DriveScripts.sessionId(1), meta: nil))
        #expect(rig.brokers.removed.isEmpty)
        #expect(rig.status(id) == .interrupted)
    }

    @Test func aDrainedBrokerWithoutAnAgentLeftIsCollected() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let (_, id) = try await incompatible(rig, after: .dead(sessionId: DriveScripts.sessionId(1), meta: nil, replay: nil, agentAlive: nil))
        #expect(rig.killed.all.isEmpty)
        #expect(rig.brokers.removed == [id])
    }

    @Test func drainIgnoresEverythingButAnIncompatibleBroker() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        await host.engine.drain(.invalid(folder: "x"))
        #expect(rig.brokers.terminated.isEmpty)
        let direct = try await rig.host(brokered: false)
        await direct.engine.drain(.incompatible(sessionId: DriveScripts.sessionId(5), meta: FakeBrokers.meta(DriveScripts.sessionId(5))))
        #expect(rig.brokers.terminated.isEmpty)
    }
}

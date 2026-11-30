import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The failure branches of stopping a broker no driver holds (`stopBroker`, `stopStray`),
/// of a drain whose agent outlives its kill, and of an untrusted session's restart.
@Suite(.timeLimit(.minutes(1)))
struct BrokerEndsEdgeTests {
    private static let node = "/usr/bin/node"

    @Test func aStrayBrokerThatCannotBeAttachedIsKept() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let stray = DriveScripts.sessionId(90)
        rig.brokers.attachFailure = .notRunning
        rig.brokers.entries = [.live(sessionId: stray, meta: FakeBrokers.meta(stray))]
        let host = try await rig.host()
        #expect(rig.lines.contains("the broker of \(stray) could not be attached"))
        #expect(rig.lines.contains("the stray broker of \(stray) was not proven stopped; kept"))
        #expect(rig.brokers.removed.isEmpty)
        #expect(await host.engine.isBrokerOnly(stray))
    }

    @Test func aStrayBrokerThatSaysSomethingBeforeItsExitIsStillProvenStopped() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let stray = DriveScripts.sessionId(90)
        rig.brokers.talkOnStop = true
        rig.brokers.entries = [.live(sessionId: stray, meta: FakeBrokers.meta(stray))]
        let host = try await rig.host()
        #expect(rig.brokers.removed == [stray])
        #expect(rig.lines.contains("stopped the broker of \(stray), which has no session"))
        #expect(await !host.engine.isBrokerOnly(stray))
    }

    @Test func withoutBrokersNoBrokerIsStopped() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host(brokered: false)
        #expect(await !host.engine.stopBroker(DriveScripts.sessionId(90)))
        #expect(rig.brokers.transports.isEmpty)
    }

    @Test func aDrainedBrokersAgentThatOutlivesItsKillLeavesTheSessionUnreachable() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        rig.brokers.hold(id)
        rig.brokers.entries = [.incompatible(sessionId: id, meta: FakeBrokers.meta(id))]
        rig.brokers.afterDrain[id] = .dead(sessionId: id, meta: FakeBrokers.meta(id), replay: nil, agentAlive: DurableRig.agent)
        rig.survivesKill.set()
        let second = try await rig.host()
        #expect(rig.brokers.terminated == [DurableRig.broker])
        #expect(rig.killed.all == ["\(DurableRig.agent.pgid):\(SIGKILL)"])
        // Its journal is not read while its agent may run: the folder stays.
        #expect(rig.brokers.removed.isEmpty)
        #expect(await second.engine.isUnreachable(id))
    }

    @Test func anUntrustedSessionsRecordedAgentIsStoppedForARestartWithoutSettingItAside() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        try rig.store.saveProcess(DurableRig.agent, executable: Self.node, sessionId: id)
        rig.brokers.entries = [.invalid(folder: id)]
        let second = try await rig.host()
        #expect(rig.killed.all.isEmpty)
        // Not an ending: the recorded agent is stopped, and the session stays as it is.
        #expect(await second.engine.stopColdAgent(of: id))
        #expect(rig.killed.all == ["\(DurableRig.agent.pgid):\(SIGKILL)"])
        #expect(try rig.store.setAsideSessions().isEmpty)
        #expect(rig.status(id) != nil)
    }
}

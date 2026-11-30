import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Z3 M-1: a journal being collected is read to its end before its folder goes, its driver
/// is unreachable from every user path, and the start-up waits for it at most
/// `DriveState.collectLimit`, so the host's start (and its control socket) never hangs on it.
@Suite(.timeLimit(.minutes(1)))
struct CollectionReachTests {
    private static let crashed = AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "")

    /// A dead broker whose journal read does not end: the start goes on after the limit.
    private func hungCollection() async throws -> (DurableRig, DurableRig.Host, String) {
        let rig = try DurableRig()
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        // The journal's events never end: the read is still under way.
        rig.agents.prepare = { stub in stub.replay = [.ready(DurableRig.ready), .row(1)] }
        rig.brokers.entries = [.dead(sessionId: id, meta: FakeBrokers.meta(id), replay: nil, agentAlive: nil)]
        let second = try await rig.host(collectLimit: .milliseconds(50))
        return (rig, second, id)
    }

    @Test func theStartGoesOnAndNoUserPathReachesTheCollection() async throws {
        let (rig, host, id) = try await hungCollection()
        defer { rig.cleanup() }
        #expect(rig.lines.contains("the journal of session \(id) is still being read"))
        let collector = try #require(rig.agents.last(of: id))
        #expect(collector.isAttached)
        let engine = host.engine
        // Send: refused with words that say why; nothing is sent to the collection's driver.
        let sent = await engine.handle(.sendText(sessionId: id, text: "hi", clientId: UUID()))
        #expect(sent.contains(.error(HostEngine.collectingMessage)))
        // Interrupt: no turn runs.
        #expect(await engine.handle(.interrupt(sessionId: id)) == [.error(HostEngine.noTurnReason)])
        // Restart and end: the stop is not proven, and the driver was never stopped.
        let restarted = await engine.handle(.restartSession(sessionId: id))
        #expect(!restarted.isEmpty)
        #expect(await !engine.stopAgent(of: id))
        #expect(await !engine.stopColdAgent(of: id))
        _ = await engine.handle(.retire(sessionId: id))
        // Hand-off and the checks before it: an agent may still be there.
        let session = try #require(try rig.store.sessions().first { $0.id == id })
        #expect(await !engine.stopForTerminal(session))
        #expect(await engine.hasBrokeredAgent(id))
        #expect(collector.stops == 0)
        // Nothing of the journal was deleted while it was read.
        #expect(rig.brokers.removed.isEmpty)
        // The journal ends: the collection finishes, deletes the folder, and a send starts
        // the session's agent again.
        collector.emit(.exited(Self.crashed))
        #expect(await eventually { rig.brokers.removed == [id] })
        #expect(await engine.collectWaiterCount(id) == 0)
        #expect(await engine.stopColdAgent(of: id))
        #expect(rig.status(id) == .interrupted)
    }
}

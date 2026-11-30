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
    /// `mode`: the session's stored mode.
    private func hungCollection(mode: PermissionMode = .rules) async throws -> (DurableRig, DurableRig.Host, String) {
        let rig = try DurableRig()
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let stored = try #require(try rig.store.sessions().first { $0.id == id })
        try rig.store.upsert(stored.with(permissionMode: mode))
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

    /// ZF3 review: a collection's driver is no agent for the checks that ask whether one
    /// runs (`liveDriver`). A laptop's message to a collecting session in a wide mode needs
    /// presence, as for any cold one, and a grant may not message it.
    @Test func aCollectingSessionHasNoAgentForPresenceOrGrants() async throws {
        let (rig, host, id) = try await hungCollection(mode: .bypass)
        defer { rig.cleanup() }
        let engine = host.engine
        let laptop = ClientOutbox()
        laptop.setFeatures(ClientFeature.current)
        laptop.setPresence(.remote(key: nil))
        let sent = await engine.handle(.sendText(sessionId: id, text: "hi", clientId: UUID()), client: laptop)
        #expect(sent == [.failure(HostError(.presenceRequired, message: PresenceGate.Refusal.missing.message))])
        _ = await engine.setStatus(of: id, to: .idle)
        #expect(await engine.grantedSessionRefusal(id, working: false) == [.error(HostEngine.grantSessionState)])
        #expect(await engine.liveDriver(id) == nil)
        // A mode switch stores the choice and tells no agent. (`setSessionModel` takes the
        // same `liveDriver`; this rig has no agent lifecycle to ask it.)
        _ = await engine.handle(.setSessionMode(sessionId: id, mode: .rules))
        #expect(try rig.store.sessions().first { $0.id == id }?.permissionMode == .rules)
        #expect(try #require(rig.agents.last(of: id)).stops == 0)
    }

    /// ZF3 review: a quit lets go of a collection's driver, which ends its events before
    /// the journal was read to its end: the folder is kept for the next start.
    @Test func aCollectionEndedByTheQuitKeepsItsFolder() async throws {
        let (rig, host, id) = try await hungCollection()
        defer { rig.cleanup() }
        await host.engine.shutdownSessions(within: .seconds(5))
        #expect(await eventually { rig.lines.contains("the journal of session \(id) was not read") })
        #expect(rig.brokers.removed.isEmpty)
    }
}

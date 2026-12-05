import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// REV1 I1: the app quits, crashes or updates while a message is being written to a session
/// under a broker. The write fails with `notRunning`, but the broker may have journaled the
/// line and handed it to the agent. The message is never reported `dropped` (which offers a
/// blind "Send again"): after the restart, the agent's journal replay settles it.
@Suite(.timeLimit(.minutes(1)))
struct UnknownInputReplayTests {
    private func send(_ host: DurableRig.Host, _ id: String, clientId: UUID) async -> [ServerMessage] {
        await host.engine.handle(.sendText(sessionId: id, text: "go", clientId: clientId))
    }

    @Test func aMessageCutOffByADetachIsSettledByTheReplayAfterTheRestart() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let stub = try #require(rig.agents.last(of: id))
        // The link goes away during both writes, as when the app quits mid-send.
        stub.sendFailure = .notRunning
        let (landed, lost) = (UUID(), UUID())
        #expect(await send(first, id, clientId: landed) == [.error(HostEngine.mayNotHaveBeenSent)])
        #expect(await send(first, id, clientId: lost) == [.error(HostEngine.mayNotHaveBeenSent)])
        #expect(try rig.store.sentInput(landed) == Store.SentInput(sessionId: id, state: nil))
        // The second host re-attaches: the replay shows the agent took the first one only.
        rig.agents.prepare = { $0.replay = [.ready(DurableRig.ready), .inputState(clientId: landed, .delivered)] }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        let second = try await rig.host()
        #expect(await eventually { (try? rig.store.sentInput(landed)?.state) == .delivered })
        #expect(try rig.store.sentInput(lost) == Store.SentInput(sessionId: id, state: nil))
        // The laptop repeats both ids: neither is sent again, and neither reads "dropped".
        #expect(await send(second, id, clientId: landed) == [.inputState(sessionId: id, clientId: landed, state: .delivered)])
        #expect(await send(second, id, clientId: lost) == [.error(HostEngine.mayNotHaveBeenSent)])
    }
}

import Foundation
import MCProtocol
import Testing
@testable import MCHost

extension HostEngine {
    /// What a restart does to the messages this run tracked: it forgets them all. The store
    /// keeps its own record (`Store+Inputs`).
    func forgetTrackedInputsAsARestartDoes() {
        compose.inputs = RecentInputs()
    }
}

/// Z3 M-2: a client that never heard an answer sends a message again after the host
/// restarted. The store's record answers it, and the agent never gets the message twice.
@Suite(.timeLimit(.minutes(1))) struct SentInputsRestartTests {
    private func send(_ h: EngineHarness, _ id: String, _ text: String, clientId: UUID) async -> [ServerMessage] {
        await h.engine.handle(.sendText(sessionId: id, text: text, clientId: clientId))
    }

    @Test func aMessageSentAgainAfterARestartIsNotSentTwice() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let c = UUID()
        let delivered = ServerMessage.inputState(sessionId: id, clientId: c, state: .delivered)
        #expect(await send(h, id, "x", clientId: c) == [delivered])
        #expect(try h.store.sentInput(c) == Store.SentInput(sessionId: id, state: .delivered))
        await h.engine.forgetTrackedInputsAsARestartDoes()
        #expect(await send(h, id, "x", clientId: c) == [delivered])
        #expect(drivers.last?.calls.inputs.map(\.text) == ["x"])
        // The same id for another session is refused, as in one run.
        let other = try await h.start()
        #expect(await send(h, other, "x", clientId: c) == [
            .inputState(sessionId: other, clientId: c, state: .dropped), .error("invalid message"),
        ])
    }

    /// The host died after handing the message over and before it heard back: the record
    /// has no state, and the repeat is told it may not have been sent, never sent again.
    @Test func aMessageWhoseSendDidNotEndIsNeverSentAgain() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let c = UUID()
        try h.store.recordSentInput(c, sessionId: id, state: nil, at: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(await send(h, id, "x", clientId: c) == [.error(HostEngine.mayNotHaveBeenSent)])
        #expect(drivers.last?.calls.inputs.isEmpty ?? true)
    }

    /// REV1 I1: a start no longer settles what the last run never heard back on. It may have
    /// reached the agent, so its repeat is told it may not have been sent, never `dropped`
    /// (which would offer a blind "Send again"), and the agent does not get it twice.
    @Test func theStartLeavesWhatTheLastRunNeverHeardBackUnknown() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let (unknown, delivered) = (UUID(), UUID())
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        try h.store.recordSentInput(unknown, sessionId: id, state: nil, at: at)
        try h.store.recordSentInput(delivered, sessionId: id, state: .delivered, at: at)
        try await h.engine.start()
        #expect(try h.store.sentInput(unknown) == Store.SentInput(sessionId: id, state: nil))
        #expect(try h.store.sentInput(delivered)?.state == .delivered)
        #expect(await send(h, id, "x", clientId: unknown) == [.error(HostEngine.mayNotHaveBeenSent)])
        let fresh = UUID()
        #expect(await send(h, id, "x", clientId: fresh) == [.inputState(sessionId: id, clientId: fresh, state: .delivered)])
        #expect(drivers.last?.calls.inputs.map(\.text) == ["x"])
    }

    /// REV1 I1: under a broker, a send whose link went away (`notRunning`, as when the app
    /// quits or updates mid-send) may have landed: it is answered "may not have been sent",
    /// its row stays unknown through a restart, and the repeat says the same. Without a
    /// broker the same failure is a plain `dropped`.
    @Test func aDurableSendThatLostItsLinkStaysUnknownThroughARestart() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let agent = try #require(drivers.last)
        agent.durable = true
        agent.sendFailure = .notRunning
        let c = UUID()
        #expect(await send(h, id, "x", clientId: c) == [.error(HostEngine.mayNotHaveBeenSent)])
        #expect(try h.store.sentInput(c) == Store.SentInput(sessionId: id, state: nil))
        await h.engine.forgetTrackedInputsAsARestartDoes()
        try await h.engine.start()
        #expect(await send(h, id, "x", clientId: c) == [.error(HostEngine.mayNotHaveBeenSent)])
        #expect(agent.calls.inputs.map(\.text) == ["x"])
        agent.durable = false
        let plain = UUID()
        #expect(await send(h, id, "y", clientId: plain) == [
            .inputState(sessionId: id, clientId: plain, state: .dropped), .error(AgentFailure.notRunning.message),
        ])
        #expect(try h.store.sentInput(plain)?.state == .dropped)
    }

    /// The engine asks the driver only about the send itself: a session that could not be
    /// started took nothing, and is `dropped`.
    @Test func aSessionThatCouldNotStartDropsTheMessage() async throws {
        let failing = ComposeAgent()
        failing.durable = true
        failing.startFailure = .notRunning
        let (h, drivers) = try await composeHarness([ComposeAgent(), failing])
        defer { h.cleanup() }
        let id = try await h.start()
        try #require(drivers.last).emit(.exited(crashExit))
        #expect(await eventually { await h.engine.liveDriver(id) == nil })
        let c = UUID()
        let replies = await send(h, id, "x", clientId: c)
        #expect(replies.first == .inputState(sessionId: id, clientId: c, state: .dropped))
        #expect(try h.store.sentInput(c)?.state == .dropped)
        #expect(failing.calls.starts == 1)
        #expect(failing.calls.inputs.isEmpty)
    }

    /// Settling against a replay: only `delivered`, only for a row of that session that is
    /// unknown or queued, and only for a message this run does not track.
    @Test func aReplaySettlesOnlyWhatItCan() async throws {
        let (h, _) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let (unknown, queued, dropped, other, missing) = (UUID(), UUID(), UUID(), UUID(), UUID())
        try h.store.recordSentInput(unknown, sessionId: id, state: nil, at: at)
        try h.store.recordSentInput(queued, sessionId: id, state: .queued, at: at)
        try h.store.recordSentInput(dropped, sessionId: id, state: .dropped, at: at)
        try h.store.recordSentInput(other, sessionId: "other", state: nil, at: at)
        await h.engine.settleReplayed(unknown, .queued, of: id)
        #expect(try h.store.sentInput(unknown)?.state == nil)
        for message in [unknown, queued, dropped, other, missing] {
            await h.engine.settleReplayed(message, .delivered, of: id)
        }
        #expect(try h.store.sentInput(unknown)?.state == .delivered)
        #expect(try h.store.sentInput(queued)?.state == .delivered)
        #expect(try h.store.sentInput(dropped)?.state == .dropped)
        #expect(try h.store.sentInput(other)?.state == nil)
        #expect(try h.store.sentInput(missing) == nil)
        // A message this run tracks is settled by its own send, not by a replay.
        let tracked = UUID()
        try h.store.recordSentInput(tracked, sessionId: id, state: nil, at: at)
        await h.engine.trackMessage(tracked, sessionId: id)
        await h.engine.settleReplayed(tracked, .delivered, of: id)
        #expect(try h.store.sentInput(tracked)?.state == nil)
    }

    /// A dropped message stays dropped after a restart; a message the agent refused is
    /// stored dropped; one whose write timed out stays unknown.
    @Test func whatBecameOfAMessageIsKept() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let agent = try #require(drivers.last)
        agent.sendFailure = .refused("busy")
        let refused = UUID()
        _ = await send(h, id, "x", clientId: refused)
        #expect(try h.store.sentInput(refused)?.state == .dropped)
        agent.sendFailure = .timedOut("write")
        let timedOut = UUID()
        #expect(await send(h, id, "y", clientId: timedOut) == [.error(HostEngine.mayNotHaveBeenSent)])
        #expect(try h.store.sentInput(timedOut) == Store.SentInput(sessionId: id, state: nil))
        // The agent's later word on a message is kept too.
        agent.sendFailure = nil
        agent.receipt = .queued
        let queued = UUID()
        _ = await send(h, id, "z", clientId: queued)
        #expect(try h.store.sentInput(queued)?.state == .queued)
        await h.engine.inputStateArrived(queued, .delivered, of: id)
        #expect(try h.store.sentInput(queued)?.state == .delivered)
    }

    /// A store that cannot be read or written does not hold a message back; it is logged.
    @Test func aBrokenStoreStillSends() async throws {
        let lines = DriveLog()
        let drivers = ComposeDrivers()
        let h = try await EngineHarness(scripts: [:], drivers: drivers.drivers, log: lines.sink)
        defer { h.cleanup() }
        let id = try await h.start()
        try h.store.rawDatabase.execute("DROP TABLE sent_inputs")
        let c = UUID()
        #expect(await send(h, id, "x", clientId: c) == [.inputState(sessionId: id, clientId: c, state: .delivered)])
        #expect(drivers.last?.calls.inputs.map(\.text) == ["x"])
        #expect(lines.contains("reading the messages sent before failed"))
        #expect(lines.contains("recording a message sent to session"))
        let reads = { lines.all.filter { $0.contains("reading the messages sent before failed") }.count }
        let before = reads()
        // A replay's word on a message this run does not track reads the store too.
        await h.engine.settleReplayed(UUID(), .delivered, of: id)
        #expect(reads() == before + 1)
    }

    @Test func theStoreKeepsTheNewestAndReadsAnUnknownStateAsUnknown() throws {
        let store = try Store(path: ":memory:")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let ids = (0...Store.maxSentInputs).map { _ in UUID() }
        for (index, id) in ids.enumerated() {
            try store.recordSentInput(id, sessionId: "s", state: .queued, at: start.addingTimeInterval(Double(index)))
        }
        #expect(try store.sentInput(ids[0]) == nil)
        #expect(try store.sentInput(ids[1])?.state == .queued)
        try store.rawDatabase.execute("UPDATE sent_inputs SET state = 'later' WHERE client_id = ?", [.text(ids[1].uuidString)])
        #expect(try store.sentInput(ids[1]) == Store.SentInput(sessionId: "s", state: nil))
        #expect(try store.sentInput(UUID()) == nil)
    }
}

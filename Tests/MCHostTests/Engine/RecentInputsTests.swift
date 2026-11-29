import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A link that drops between a send and its answer (spec §7a row 3): the client sends the
/// same `clientId` again, and the host gives the message to its agent exactly once.
@Suite(.timeLimit(.minutes(1))) struct RecentInputsTests {
    private func send(_ h: EngineHarness, _ id: String, _ text: String, clientId: UUID?, client: ClientOutbox? = nil) async -> [ServerMessage] {
        await h.engine.handle(.sendText(sessionId: id, text: text, clientId: clientId), client: client)
    }

    // MARK: The engine

    @Test func aMessageSentJustBeforeTheDropIsNotSentTwice() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let c = UUID()
        // The first answer was lost with the link; the client sends the same id again.
        #expect(await send(h, id, "x", clientId: c) == [.inputState(sessionId: id, clientId: c, state: .delivered)])
        #expect(await send(h, id, "x", clientId: c) == [.inputState(sessionId: id, clientId: c, state: .delivered)])
        #expect(drivers.last?.calls.inputs.map(\.text) == ["x"])
    }

    @Test func aRepeatWhileTheSendIsUnderWayIsAnsweredWhenItReturns() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let agent = try #require(drivers.last)
        let gate = AsyncStream<Void>.makeStream()
        agent.sendGate = { for await _ in gate.stream { return } }
        let (old, new) = (ClientOutbox(), ClientOutbox())
        let c = UUID()
        let first = Task { await send(h, id, "x", clientId: c, client: old) }
        #expect(await eventually { agent.calls.inputs.count == 1 })
        // The old link died; the new one repeats: nothing is claimed before the agent answers.
        #expect(await send(h, id, "x", clientId: c, client: new) == [])
        gate.continuation.yield()
        let delivered = ServerMessage.inputState(sessionId: id, clientId: c, state: .delivered)
        #expect(await first.value == [delivered])
        #expect(await received(new) == [delivered])
        #expect(await received(old).isEmpty)
        #expect(agent.calls.inputs.count == 1)
    }

    @Test func theAgentsLaterWordGoesToTheConnectionThatRepeated() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let agent = try #require(drivers.last)
        agent.receipt = .queued
        let (old, new) = (ClientOutbox(), ClientOutbox())
        let c = UUID()
        let queued = ServerMessage.inputState(sessionId: id, clientId: c, state: .queued)
        #expect(await send(h, id, "x", clientId: c, client: old) == [queued])
        #expect(await send(h, id, "x", clientId: c, client: new) == [queued])
        agent.emit(.inputState(clientId: c, .delivered))
        #expect(await eventually { await h.engine.inputState(of: c) == .delivered })
        #expect(await received(new) == [.inputState(sessionId: id, clientId: c, state: .delivered)])
        #expect(await received(old).isEmpty)
    }

    @Test func aRepeatIsAnsweredFromMemoryWhateverBecameOfTheSession() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let c = UUID()
        _ = await send(h, id, "x", clientId: c)
        try h.store.rawDatabase.execute("DROP TABLE sessions")
        #expect(await send(h, id, "x", clientId: c) == [.inputState(sessionId: id, clientId: c, state: .delivered)])
        #expect(drivers.last?.calls.inputs.count == 1)
    }

    @Test func everyRefusedMessageWithAClientIdIsAnsweredDropped() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let c = UUID()
        func dropped(_ session: String, _ reason: String) -> [ServerMessage] {
            [.inputState(sessionId: session, clientId: c, state: .dropped), .error(reason)]
        }
        let over = String(repeating: "t", count: HostEngine.maxTextBytes + 1)
        #expect(await send(h, id, over, clientId: c) == dropped(id, "text too long"))
        #expect(await send(h, id, "a\u{1B}b", clientId: c) == dropped(id, "invalid characters"))
        #expect(await send(h, id, "  ", clientId: c) == dropped(id, HostEngine.emptyMessageReason))
        #expect(await send(h, "nope", "x", clientId: c) == dropped("nope", "unknown session"))
        let mention = Mention(kind: .file, name: "a", path: "../secret")
        #expect(await h.engine.handle(.sendText(sessionId: id, text: "x", clientId: c, mentions: [mention]))
            == dropped(id, HostEngine.invalidMention))
        // An id the client could not be told back is answered with the error alone.
        for hostile in ["", String(repeating: "s", count: 129)] {
            #expect(await send(h, hostile, "x", clientId: c) == [.error("unknown session")])
        }
        // None of them was tracked: the same id still sends, once.
        #expect(await send(h, id, "x", clientId: c) == [.inputState(sessionId: id, clientId: c, state: .delivered)])
        #expect(drivers.last?.calls.inputs.map(\.text) == ["x"])
        try h.store.rawDatabase.execute("DROP TABLE sessions")
        let d = UUID()
        #expect(await send(h, id, "y", clientId: d) == [
            .inputState(sessionId: id, clientId: d, state: .dropped), .error("store failure"),
        ])
    }

    @Test func aDecisionSentTwiceAcrossAReconnectAnswersOnce() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.tool())
        let (old, new) = (ClientOutbox(), ClientOutbox())
        let decide = ClientMessage.decide(id: record.id, verdict: .allow, message: nil)
        #expect(await rig.engine.handle(decide, client: old) == [])
        // The client never heard the resolution and sends the plain verdict again.
        let again = await rig.engine.handle(decide, client: new)
        #expect(again.count == 1 && again.first?.hostEvent?.resolvedDecision?.status == .allowed)
        #expect(rig.stub.calls.answers == [.allow(scope: .once, switchMode: nil)])
    }

    // MARK: The bounds

    @Test func trackingIsBoundedAndKeepsTheNewest() {
        var inputs = RecentInputs()
        let ids = (0..<(RecentInputs.maxTracked * 3)).map { _ in UUID() }
        for id in ids { inputs.track(id, sessionId: "s", client: nil) }
        #expect(inputs.count <= RecentInputs.maxTracked)
        #expect(inputs[ids.last!] != nil)
        #expect(inputs[ids.first!] == nil)
        inputs.track(ids.last!, sessionId: "other", client: nil)
        #expect(inputs[ids.last!]?.sessionId == "s")
        // A final state stays final.
        inputs.note(ids.last!, .delivered)
        inputs.note(ids.last!, .queued)
        #expect(inputs[ids.last!]?.state == .delivered)
        #expect(inputs[ids.last!]?.isSending == false)
        inputs.note(ids.last!, .dropped)
        inputs.note(ids.last!, .delivered)
        #expect(inputs[ids.last!]?.state == .dropped)
        inputs.note(UUID(), .dropped)
        inputs.noteUncertain(UUID())
        // Without a word on a message, the caller's own answer stands.
        #expect(inputs.state(of: UUID(), or: .queued) == .queued)
        #expect(inputs.state(of: ids.last!, or: .queued) == .dropped)
        #expect(inputs.settled(ids.last!) == .dropped)
        #expect(inputs.settled(UUID()) == .delivered)
    }

    @Test func aRepeatTakesTheMessageOverOnlyForItsOwnSession() {
        var inputs = RecentInputs()
        let (c, old, new) = (UUID(), ClientOutbox(), ClientOutbox())
        #expect(inputs.repeatAnswer(c, sessionId: "s", client: new) == nil)
        inputs.track(c, sessionId: "s", client: old)
        #expect(inputs.repeatAnswer(c, sessionId: "other", client: new) == .otherSession)
        #expect(inputs[c]?.client === old)
        #expect(inputs.repeatAnswer(c, sessionId: "s", client: nil) == .underWay)
        #expect(inputs[c]?.client === old)
        #expect(inputs.repeatAnswer(c, sessionId: "s", client: new) == .underWay)
        #expect(inputs[c]?.client === new)
        inputs.noteUncertain(c)
        #expect(inputs.repeatAnswer(c, sessionId: "s", client: nil) == .uncertain)
        inputs.note(c, .queued)
        #expect(inputs.repeatAnswer(c, sessionId: "s", client: nil) == .known(.queued))
    }
}

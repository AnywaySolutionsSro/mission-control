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
        let (old, new, other) = (ClientOutbox(), ClientOutbox(), ClientOutbox())
        let c = UUID()
        let queued = ServerMessage.inputState(sessionId: id, clientId: c, state: .queued)
        #expect(await send(h, id, "x", clientId: c, client: old) == [queued])
        // The old link closed: the new one takes the message over.
        old.finish()
        #expect(old.isClosed)
        #expect(await send(h, id, "x", clientId: c, client: new) == [queued])
        // A third, still open beside it, is bound as well: neither loses the agent's word.
        #expect(await send(h, id, "x", clientId: c, client: other) == [queued])
        #expect(await send(h, id, "x", clientId: c, client: other) == [queued])
        agent.emit(.inputState(clientId: c, .delivered))
        #expect(await eventually { await h.engine.inputState(of: c) == .delivered })
        let delivered = ServerMessage.inputState(sessionId: id, clientId: c, state: .delivered)
        #expect(await received(new) == [delivered])
        #expect(await received(other) == [delivered])
        #expect(await received(old).isEmpty)
        #expect(agent.calls.inputs.count == 1)
    }

    @Test func aRepeatWithoutAConnectionWaitsForTheAnswer() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let agent = try #require(drivers.last)
        let gate = AsyncStream<Void>.makeStream()
        agent.sendGate = { for await _ in gate.stream { return } }
        let c = UUID()
        let first = Task { await send(h, id, "x", clientId: c) }
        #expect(await eventually { agent.calls.inputs.count == 1 })
        let repeated = Task { await send(h, id, "x", clientId: c) }
        #expect(await eventually { await h.engine.repeatWaiterCount(c) == 1 })
        gate.continuation.yield()
        let delivered = [ServerMessage.inputState(sessionId: id, clientId: c, state: .delivered)]
        #expect(await first.value == delivered)
        #expect(await repeated.value == delivered)
        #expect(agent.calls.inputs.count == 1)
    }

    /// A waiting repeat whose caller gives up (its task is cancelled) is let go at once with
    /// no answer: it never hangs until the first send returns, and the send is not disturbed.
    @Test func aCancelledRepeatStopsWaiting() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let agent = try #require(drivers.last)
        let gate = AsyncStream<Void>.makeStream()
        agent.sendGate = { for await _ in gate.stream { return } }
        let c = UUID()
        let first = Task { await send(h, id, "x", clientId: c) }
        #expect(await eventually { agent.calls.inputs.count == 1 })
        let repeated = Task { await send(h, id, "x", clientId: c) }
        #expect(await eventually { await h.engine.repeatWaiterCount(c) == 1 })
        let patient = Task { await send(h, id, "x", clientId: c) }
        #expect(await eventually { await h.engine.repeatWaiterCount(c) == 2 })
        repeated.cancel()
        #expect(await eventually { await h.engine.repeatWaiterCount(c) == 1 })
        gate.continuation.yield()
        let delivered = [ServerMessage.inputState(sessionId: id, clientId: c, state: .delivered)]
        #expect(await first.value == delivered)
        #expect(await repeated.value == [])
        // The repeat still waiting is not let go with it: it gets the send's answer.
        #expect(await patient.value == delivered)
        #expect(agent.calls.inputs.count == 1)
    }

    /// A repeat that is already cancelled when it arrives does not wait at all.
    @Test func aRepeatCancelledBeforeItArrivesDoesNotWait() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let agent = try #require(drivers.last)
        let gate = AsyncStream<Void>.makeStream()
        agent.sendGate = { for await _ in gate.stream { return } }
        let c = UUID()
        let first = Task { await send(h, id, "x", clientId: c) }
        #expect(await eventually { agent.calls.inputs.count == 1 })
        let engine = h.engine
        let answered = Mutex(false)
        let repeated = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let reply = await engine.handle(.sendText(sessionId: id, text: "x", clientId: c))
            answered.withLock { $0 = true }
            return reply
        }
        // The gate opens only after this: a repeat that waited would fail here, not hang.
        #expect(await eventually { answered.withLock { $0 } })
        #expect(await engine.repeatWaiterCount(c) == 0)
        gate.continuation.yield()
        #expect(await repeated.value == [])
        #expect(await first.value == [.inputState(sessionId: id, clientId: c, state: .delivered)])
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
        inputs.sendEnded(UUID())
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
        #expect(inputs[c]?.clients.map(\.id) == [old.id])
        #expect(inputs.repeatAnswer(c, sessionId: "s", client: nil) == .underWay)
        #expect(inputs[c]?.clients.map(\.id) == [old.id])
        #expect(inputs.repeatAnswer(c, sessionId: "s", client: new) == .underWay)
        #expect(inputs[c]?.clients.map(\.id) == [old.id, new.id])
        old.finish()
        #expect(inputs.repeatAnswer(c, sessionId: "s", client: new) == .underWay)
        #expect(inputs[c]?.clients.map(\.id) == [new.id])
        // At most `maxClients` stay, the newest.
        let many = (0..<(RecentInputs.maxClients + 2)).map { _ in ClientOutbox() }
        many.forEach { _ = inputs.repeatAnswer(c, sessionId: "s", client: $0) }
        #expect(inputs[c]?.clients.map(\.id) == many.suffix(RecentInputs.maxClients).map(\.id))
        inputs.track(UUID(), sessionId: "s", client: nil)
        // A connection that went is not kept alive by the messages it sent.
        let released = UUID()
        do {
            let outbox = ClientOutbox()
            inputs.track(released, sessionId: "s", client: outbox)
            #expect(inputs[released]?.clients.first === outbox)
        }
        #expect(inputs[released]?.clients.isEmpty == true)
        inputs.sendEnded(c)
        #expect(inputs.repeatAnswer(c, sessionId: "s", client: nil) == .uncertain)
        inputs.note(c, .queued)
        #expect(inputs.repeatAnswer(c, sessionId: "s", client: nil) == .known(.queued))
    }
}

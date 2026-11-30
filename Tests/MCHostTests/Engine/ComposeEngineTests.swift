import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// The composer over the drivers: messages, taking one back, and interrupting a turn.
@Suite(.timeLimit(.minutes(1))) struct ComposeEngineTests {
    private func send(
        _ h: EngineHarness, _ id: String, _ text: String, clientId: UUID? = UUID(), mentions: [Mention]? = nil,
        client: ClientOutbox? = nil
    ) async -> [ServerMessage] {
        await h.engine.handle(.sendText(sessionId: id, text: text, clientId: clientId, mentions: mentions), client: client)
    }

    // MARK: Sending

    @Test func sendingToAColdSessionResumesItFirst() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start(prompt: "fix the bug")
        let conversation = try #require(try h.store.launch(sessionId: id)?.conversationId)
        await h.engine.stopAgent(of: id)
        #expect(await h.engine.liveSessionIds.isEmpty)
        let clientId = UUID()
        #expect(await send(h, id, "and the tests", clientId: clientId) == [.inputState(sessionId: id, clientId: clientId, state: .delivered)])
        #expect(h.recorder.specs.last?.conversation == .resume(id: conversation))
        #expect(drivers.launched.count == 2)
        #expect(drivers.last?.calls.inputs.map(\.text) == ["and the tests"])
        #expect(drivers.last?.calls.inputs.first?.clientId == clientId)
        #expect(await h.status(id) == .working)
    }

    @Test func aMessageDuringATurnIsInjectedAndReported() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start(prompt: "fix the bug")
        let agent = try #require(drivers.last)
        agent.receipt = .injected
        let (c1, c2) = (ClientOutbox(), ClientOutbox())
        let clientId = UUID()
        let reply = await send(h, id, "also the docs", clientId: clientId, client: c2)
        #expect(reply == [.inputState(sessionId: id, clientId: clientId, state: .delivered)])
        // What the agent says later goes to the client that sent it, and to no other.
        agent.emit(.inputState(clientId: clientId, .dropped))
        agent.emit(.inputState(clientId: UUID(), .dropped))
        #expect(await eventually { await h.engine.inputState(of: clientId) == .dropped })
        #expect(await received(c2) == [.inputState(sessionId: id, clientId: clientId, state: .dropped)])
        #expect(await received(c1).isEmpty)
    }

    @Test func aQueuedMessageSaysSoAndLaterStatesReplaceIt() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start(prompt: "fix the bug")
        let agent = try #require(drivers.last)
        agent.receipt = .queued
        let clientId = UUID()
        #expect(await send(h, id, "next", clientId: clientId) == [.inputState(sessionId: id, clientId: clientId, state: .queued)])
        // The agent took it before the send returned: the answer says so.
        let early = UUID()
        agent.duringSend = [.inputState(clientId: early, .delivered)]
        _ = await send(h, id, "after", clientId: early)
        #expect(await eventually { await h.engine.inputState(of: early) == .delivered })
        #expect(await send(h, id, "after", clientId: early) == [.inputState(sessionId: id, clientId: early, state: .delivered)])
    }

    @Test func aRepeatedClientIdIsAcknowledgedAndNotSentAgain() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start(prompt: "fix the bug")
        let other = try await h.start()
        let clientId = UUID()
        #expect(await send(h, id, "once", clientId: clientId) == [.inputState(sessionId: id, clientId: clientId, state: .delivered)])
        #expect(await send(h, id, "once", clientId: clientId) == [.inputState(sessionId: id, clientId: clientId, state: .delivered)])
        #expect(drivers.launched[0].calls.inputs.map(\.text) == ["fix the bug", "once"])
        // The same id for another session is not a resend.
        #expect(await send(h, other, "once", clientId: clientId) == [
            .inputState(sessionId: other, clientId: clientId, state: .dropped), .error("invalid message"),
        ])
        #expect(drivers.launched[1].calls.inputs.isEmpty)
    }

    @Test func aMessageWithoutAClientIdIsSentAndNotAnswered() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        #expect(await send(h, id, "hello there", clientId: nil).isEmpty)
        #expect(drivers.last?.calls.inputs.map(\.text) == ["hello there"])
        #expect(await h.status(id) == .working)
    }

    @Test func textIsValidatedBeforeItReachesTheAgent() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let over = String(repeating: "t", count: HostEngine.maxTextBytes + 1)
        #expect(await send(h, id, over, clientId: nil) == [.error("text too long")])
        for text in ["hi\u{0}", "\u{1B}[2J", "x\u{90}y", "a\u{7F} b"] {
            #expect(await send(h, id, text, clientId: nil) == [.error("invalid characters")])
        }
        #expect(await send(h, id, " \n\t ", clientId: nil) == [.error("empty message")])
        #expect(await send(h, "nope", "hello", clientId: nil) == [.error("unknown session")])
        #expect(drivers.last?.calls.inputs.isEmpty == true)
        // Line breaks are normalised first, and the cap counts the normalised text.
        let fits = String(repeating: "x\r\n", count: HostEngine.maxTextBytes / 2)
        #expect(await send(h, id, fits, clientId: nil).isEmpty)
        _ = await send(h, id, "one\r\ntwo\rthree\tfour", clientId: nil)
        #expect(drivers.last?.calls.inputs.last?.text == "one\ntwo\nthree\tfour")
    }

    @Test func mentionsAreCheckedAndUnknownKindsDropped() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let refused: [[Mention]] = [
            [Mention(kind: .file, name: "a", path: "../secret")], [Mention(kind: .file, name: "a", path: "/etc/passwd")],
            [Mention(kind: .file, name: "a", path: "")], [Mention(kind: .file, name: "a\u{1B}", path: "a.swift")],
            [Mention(kind: .file, name: String(repeating: "n", count: 257), path: nil)],
            [Mention(kind: .file, name: "a", path: "a/./b")], [Mention(kind: .image, name: "a", path: "/tmp/shot.png")],
        ]
        for mentions in refused {
            #expect(await send(h, id, "look", clientId: nil, mentions: mentions) == [.error("invalid mention")])
        }
        let many = (0...HostEngine.maxMentions).map { Mention(kind: .agent, name: "a\($0)", path: nil) }
        #expect(await send(h, id, "look", clientId: nil, mentions: many) == [.error("too many mentions")])
        #expect(drivers.last?.calls.inputs.isEmpty == true)
        // An upload of this session is named by its host path; unknown kinds are dropped.
        let upload = h.paths.root.appendingPathComponent("attachments/\(id)/shot-0a1b2c3d.png").path
        let mentions = [
            Mention(kind: .image, name: "shot.png", path: upload), Mention(kind: .file, name: "a.swift", path: "src/a.swift"),
            Mention(kind: .agent, name: "planner", path: nil), Mention(kind: .unknown, name: "x", path: nil),
        ]
        _ = await send(h, id, "", mentions: mentions)
        #expect(drivers.last?.calls.inputs.last?.mentions == Array(mentions.prefix(3)))
        let long = Mention(kind: .file, name: "a", path: String(repeating: "a/", count: 2_100))
        #expect(await send(h, id, "look", clientId: nil, mentions: [long]) == [.error("invalid mention")])
        // Another session's upload, or one in a folder below, is not this session's.
        for path in [h.paths.root.appendingPathComponent("attachments/other/shot.png").path, upload + "/x", upload.replacingOccurrences(of: "shot", with: "../shot")] {
            #expect(await send(h, id, "look", clientId: nil, mentions: [Mention(kind: .image, name: "s", path: path)]) == [.error("invalid mention")])
        }
    }

    @Test func aTerminalSessionRefusesStructuredInput() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        try h.store.setDrive(.terminal, sessionId: id)
        #expect(await h.engine.handle(.sendText(sessionId: id, text: "x")) == [.error("this conversation is open in a terminal")])
        #expect(drivers.last?.calls.inputs.isEmpty == true)
    }

    @Test func aTypedPaletteCommandIsDroppedWithAVisibleHint() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        drivers.last?.sendFailure = .refused("Use the command palette for /mcp")
        let clientId = UUID()
        #expect(await send(h, id, "/mcp disable github", clientId: clientId) == [
            .inputState(sessionId: id, clientId: clientId, state: .dropped), .error("Use the command palette for /mcp"),
        ])
        #expect(HostEngine.paletteHint(.refused("unknown message")) == nil)
        #expect(HostEngine.paletteHint(.notRunning) == nil)
        // A resend of a dropped message is answered as dropped, not sent.
        #expect(await send(h, id, "/mcp", clientId: clientId) == [.inputState(sessionId: id, clientId: clientId, state: .dropped)])
        #expect(drivers.last?.calls.inputs.count == 1)
    }

    @Test func aWriteThatTimedOutMayHaveLandedAndIsNotDropped() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        drivers.last?.sendFailure = .timedOut("write")
        let clientId = UUID()
        #expect(await send(h, id, "maybe", clientId: clientId) == [.error(HostEngine.mayNotHaveBeenSent)])
        // Never "send it again": a repeat says the same, and is not sent twice.
        #expect(await send(h, id, "maybe", clientId: clientId) == [.error(HostEngine.mayNotHaveBeenSent)])
        #expect(drivers.last?.calls.inputs.count == 1)
        #expect(await h.status(id) == .idle)
    }

    /// A repeat made from inside the send itself (`ComposeAgent.whileSending`), from another
    /// connection: it is answered at once with nothing and never waits on the send it is part
    /// of, and the send's answer reaches that connection when it returns. Unlike
    /// `RecentInputsTests.aRepeatWhileTheSendIsUnderWayIsAnsweredWhenItReturns` (a repeat beside
    /// a gated send), this pins the re-entrant case, which once hung this suite.
    @Test func aRepeatDuringTheSendWaits() async throws {
        let agent = ComposeAgent()
        let (h, _) = try await composeHarness([agent])
        defer { h.cleanup() }
        let id = try await h.start()
        let clientId = UUID()
        let engine = h.engine
        let (first, second) = (ClientOutbox(), ClientOutbox())
        let repeated = Mutex<[ServerMessage]?>(nil)
        agent.whileSending = {
            let reply = await engine.handle(.sendText(sessionId: id, text: "again", clientId: clientId), client: second)
            repeated.withLock { $0 = reply }
        }
        let delivered = ServerMessage.inputState(sessionId: id, clientId: clientId, state: .delivered)
        #expect(await send(h, id, "once", clientId: clientId, client: first) == [delivered])
        #expect(repeated.withLock { $0 } == [])
        #expect(await received(second) == [delivered])
        #expect(await received(first).isEmpty)
        #expect(agent.calls.inputs.count == 1)
    }

    /// The send's tracking can be forgotten while it is under way (`RecentInputs.maxTracked`
    /// newer sends): its sender still gets its answer, and no other connection does.
    @Test func aSendWhoseTrackingWasForgottenMeanwhileAnswersItsSenderAlone() async throws {
        let agent = ComposeAgent()
        let (h, _) = try await composeHarness([agent])
        defer { h.cleanup() }
        let id = try await h.start()
        let clientId = UUID()
        let engine = h.engine
        let sender = ClientOutbox()
        agent.whileSending = { await engine.forgetTrackedInputs() }
        let delivered = ServerMessage.inputState(sessionId: id, clientId: clientId, state: .delivered)
        #expect(await send(h, id, "once", clientId: clientId, client: sender) == [delivered])
        #expect(await received(sender).isEmpty)
        #expect(agent.calls.inputs.count == 1)
    }

    @Test func aRefusalNamesNoSessionIdItMayNotTellBack() async throws {
        let (h, _) = try await composeHarness()
        defer { h.cleanup() }
        let long = String(repeating: "s", count: 129)
        #expect(await h.engine.handle(.sendText(sessionId: long, text: "hi", clientId: UUID())) == [.error(HostErrorText.unknownSession)])
        #expect(await h.engine.handle(.sendText(sessionId: "", text: "", clientId: UUID())) == [.error(HostEngine.emptyMessageReason)])
    }

    @Test func anyOtherFailureIsDroppedWithFixedWords() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        drivers.last?.sendFailure = .notRunning
        let clientId = UUID()
        #expect(await send(h, id, "gone", clientId: clientId) == [
            .inputState(sessionId: id, clientId: clientId, state: .dropped), .error("The agent is not running."),
        ])
        #expect(await send(h, id, "gone", clientId: nil) == [.error("The agent is not running.")])
    }

    @Test func aSessionWhoseAgentCannotStartSaysSo() async throws {
        let h = try await stubHarness([])
        defer { h.cleanup() }
        let session = try h.addSession(id: "s-1", status: .idle)
        let clientId = UUID()
        #expect(await send(h, session.id, "hello", clientId: clientId) == [
            .inputState(sessionId: session.id, clientId: clientId, state: .dropped), .error("This agent cannot do that."),
        ])
    }

    @Test func aStoreFailureRefusesTheMessage() async throws {
        let (h, _) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        try h.store.rawDatabase.execute("DROP TABLE sessions")
        #expect(await send(h, id, "hello", clientId: nil) == [.error("store failure")])
    }

    // MARK: Taking a message back

    @Test func cancelInputIsAlwaysAnswered() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start(prompt: "fix the bug")
        let agent = try #require(drivers.last)
        let cancel = { (clientId: UUID) in await h.engine.handle(.cancelInput(sessionId: id, clientId: clientId)) }
        // Unknown: dropped, and the agent is not asked.
        let unknown = UUID()
        #expect(await cancel(unknown) == [.inputState(sessionId: id, clientId: unknown, state: .dropped)])
        // Already taken: delivered, without asking.
        let taken = UUID()
        _ = await send(h, id, "taken", clientId: taken)
        #expect(await cancel(taken) == [.inputState(sessionId: id, clientId: taken, state: .delivered)])
        #expect(agent.calls.cancels.isEmpty)
        // Waiting: the agent takes it back.
        agent.receipt = .queued
        let waiting = UUID()
        _ = await send(h, id, "waiting", clientId: waiting)
        #expect(await cancel(waiting) == [.inputState(sessionId: id, clientId: waiting, state: .dropped)])
        #expect(agent.calls.cancels == [waiting])
        #expect(await cancel(waiting) == [.inputState(sessionId: id, clientId: waiting, state: .dropped)])
        // The agent says it already took it, or cannot say: delivered.
        let late = UUID()
        _ = await send(h, id, "late", clientId: late)
        agent.cancelFailure = .refused("not cancelled")
        #expect(await cancel(late) == [.inputState(sessionId: id, clientId: late, state: .delivered)])
        #expect(await h.engine.handle(.cancelInput(sessionId: "nope", clientId: late)) == [.error("unknown session")])
    }

    @Test func aMessageWaitingForAnAgentThatIsGoneIsDropped() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        drivers.last?.receipt = .queued
        let clientId = UUID()
        _ = await send(h, id, "waiting", clientId: clientId)
        await h.engine.stopAgent(of: id)
        #expect(await h.engine.handle(.cancelInput(sessionId: id, clientId: clientId)) == [
            .inputState(sessionId: id, clientId: clientId, state: .dropped)
        ])
        // A message of another session is unknown here.
        let other = try await h.start()
        #expect(await h.engine.handle(.cancelInput(sessionId: other, clientId: clientId)) == [
            .inputState(sessionId: other, clientId: clientId, state: .dropped)
        ])
    }

    @Test func aDropRacingTheCancelWins() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let agent = try #require(drivers.last)
        agent.receipt = .queued
        let clientId = UUID()
        _ = await send(h, id, "waiting", clientId: clientId)
        agent.emit(.inputState(clientId: clientId, .dropped))
        #expect(await eventually { await h.engine.inputState(of: clientId) == .dropped })
        agent.cancelFailure = .refused("unknown message")
        #expect(await h.engine.handle(.cancelInput(sessionId: id, clientId: clientId)) == [
            .inputState(sessionId: id, clientId: clientId, state: .dropped)
        ])
    }

    // MARK: Interrupting

    @Test func anInterruptReachesTheLiveAgentOnly() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start(prompt: "fix the bug")
        #expect(await h.engine.handle(.interrupt(sessionId: id)).isEmpty)
        #expect(drivers.last?.calls.interrupts == 1)
        drivers.last?.interruptFailure = .timedOut("interrupt")
        #expect(await h.engine.handle(.interrupt(sessionId: id)) == [.error("The agent did not answer in time.")])
        await h.engine.stopAgent(of: id)
        // Nothing runs: nothing to interrupt, nothing is started for it, and the answer says so.
        #expect(await h.engine.handle(.interrupt(sessionId: id)) == [.error(HostEngine.noTurnReason)])
        #expect(drivers.launched.count == 1)
        #expect(await h.engine.handle(.interrupt(sessionId: "nope")) == [.error("unknown session")])
    }
}

extension HostEngine {
    /// Forgets every message tracked for repeats, as `RecentInputs` does past `maxTracked`.
    func forgetTrackedInputs() {
        compose.inputs = RecentInputs()
    }
}

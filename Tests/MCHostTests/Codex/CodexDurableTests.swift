import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X5: a Codex session whose app-server runs under a broker. Its writes can be repeated
/// without being doubled, a slow or lost link never stops the process, the session can let
/// go of it, and only an API key or a sandbox Octopod never asks for stops a process that
/// was already running.
@Suite(.timeLimit(.minutes(2)))
struct CodexDurableTests {
    private typealias H = CodexHarness
    private typealias R = CodexRestore
    private typealias D = CodexDurable
    private let allow = ApprovalAnswer.allow(scope: .once, switchMode: nil)
    private static let midTurn = "codex/journal-mid-turn"
    private static let open = "codex/journal-open-approval"

    private static func note(_ method: String, _ params: JSONValue) -> JSONValue {
        ["method": .string(method), "params": params]
    }

    private static func turnEnd(_ turn: String = "turn-1") -> JSONValue {
        note("turn/completed", ["threadId": .string(CodexHarness.thread), "turn": ["id": .string(turn), "status": "completed"]])
    }

    private static func turnStart(_ turn: String) -> JSONValue {
        note("turn/started", ["threadId": .string(CodexHarness.thread), "turn": ["id": .string(turn)]])
    }

    /// A command approval of `turn`, as a line of app-server's.
    private static func ask(_ id: Int, turn: String = "turn-1", command: String = "ls") -> JSONValue {
        ["id": .number(Double(id)), "method": "item/commandExecution/requestApproval", "params": [
            "threadId": .string(CodexHarness.thread), "turnId": .string(turn), "itemId": "exec-9", "kind": "command",
            "command": .string(command), "cwd": .string(CodexHarness.cwd), "availableDecisions": ["accept", "decline"],
        ]]
    }

    private static func digest(_ line: JSONValue) -> String {
        CodexSession.digest(of: Data(ScriptMatcher.text(line).utf8))
    }

    /// The id the answer to the approval of the approval journals goes out under.
    private static func journaledAnswerId() -> UUID {
        let asked = R.replay(open).records[22].line
        return CodexSession.derivedId("answer", "0", CodexSession.digest(of: asked))
    }

    // MARK: Write ids

    @Test func everyWriteGoesOutUnderAnIdThatARepeatWouldHaveToo() async throws {
        let (session, transport) = try await D.launched()
        let events = CodexEvents(session.events)
        // The handshake: each request under an id made from its JSON-RPC id, `initialized` from its method.
        #expect(transport.writes.count == 9)
        #expect(transport.writes.first?.id == CodexSession.derivedId("request", "1", ""))
        #expect(transport.writes[1] == .init(id: CodexSession.derivedId("notification", "initialized", ""), line: ["method": "initialized"]))
        // A message: the id the client gave it.
        _ = try await session.send(codexInput("go", id: R.message))
        #expect(transport.writes.last?.id == R.message && transport.writes.last?.line["method"] == "turn/start")
        // An answer: made from the request's id and its line.
        transport.live.feed(Self.ask(0))
        #expect(await events.wait { !$0.compactMap(\.codexApproval).isEmpty })
        try await session.answer(AgentRequestID(raw: "0"), with: .deny(message: nil))
        #expect(transport.writes.last?.id == CodexSession.derivedId("answer", "0", Self.digest(Self.ask(0))))
        #expect(transport.writes.last?.line == ["id": 0, "result": ["decision": "decline"]])
        // A refusal is an answer too.
        let odd: JSONValue = ["id": "x1", "method": "not/aMethod", "params": [:]]
        transport.live.feed(odd)
        #expect(await codexEventually { transport.writes.count == 12 })
        #expect(transport.writes.last?.id == CodexSession.derivedId("answer", "s:x1", Self.digest(odd)))
        // A second message joins the turn, under its own id.
        let second = UUID()
        #expect(try await session.send(codexInput("more", id: second)) == .injected)
        #expect(transport.writes.last?.id == second && transport.writes.last?.line["method"] == "turn/steer")
        // Never a write without an id, and every id is another.
        #expect(transport.plainWrites == 0)
        #expect(Set(transport.writes.map(\.id)).count == 13)
        await session.detach()
    }

    @Test func anAnswerHasTheSameIdAfterARestart() async throws {
        // Two hosts, one after the other, answer the same open request: one write for the broker.
        var ids: [UUID] = []
        for _ in 0..<2 {
            let (session, transport) = D.make(replay: Self.open)
            try await session.start()
            try await session.answer(R.approval, with: allow)
            ids += transport.writes.map(\.id)
            await session.detach()
        }
        #expect(ids == [Self.journaledAnswerId(), Self.journaledAnswerId()])
    }

    @Test func theAnswerToAnIdTheProcessUsedAgainIsAnotherWrite() async throws {
        // The journal holds request 0 and its answer. app-server asks under 0 again, for something else.
        let again = Self.ask(0, command: "rm -rf build")
        let replay = R.replay("codex/journal-answered-approval", then: [
            (.hostToAgent, ["id": 20, "method": "turn/start", "params": [:]]), (.agentToHost, Self.turnStart("turn-2")), (.agentToHost, again),
        ])
        let (session, transport) = D.make(replay: replay)
        try await session.start()
        #expect(await session.openRequests == [R.approval])
        #expect(await session.answeredRequests.isEmpty)
        try await session.answer(R.approval, with: allow)
        #expect(transport.writes.map(\.id) == [CodexSession.derivedId("answer", "0", Self.digest(again))])
        #expect(transport.writes.first?.id != Self.journaledAnswerId())
        #expect(await session.answeredRequests == [R.approval])
        await session.detach()
    }

    @Test func derivedIdsAreStableAndApart() async {
        let one = CodexSession.derivedId("answer", "7", "abc")
        #expect(one == CodexSession.derivedId("answer", "7", "abc"))
        #expect(Set([one, CodexSession.derivedId("request", "7", "abc"), CodexSession.derivedId("answer", "8", "abc"),
                     CodexSession.derivedId("answer", "7", "abd")]).count == 4)
        // A version 5 UUID in form.
        #expect(one.uuidString.dropFirst(14).first == "5")
        #expect(CodexSession.idText(.number(7)) == "7" && CodexSession.idText(.string("7")) == "s:7")
        #expect(CodexSession.digest(of: Data("a".utf8)).count == 64 && CodexSession.digest(of: Data("a".utf8)) != CodexSession.digest(of: Data("b".utf8)))
        // An answer nobody saw the request of, and an error that names no request, still have an id.
        let (session, _) = D.make(replay: nil)
        #expect(await session.writeId(of: .result(id: .number(3), [:])) == CodexSession.derivedId("answer", "3", ""))
        #expect(await session.writeId(of: .error(id: nil, code: 1, message: "")) == CodexSession.derivedId("answer", "", ""))
    }

    // MARK: Writes that are late, refused or lost

    @Test func aWriteThatTimedOutIsRepeatedUnderItsId() async throws {
        let (session, transport) = D.make(replay: Self.open)
        try await session.start()
        transport.failWrites([.writeFailed(errno: ETIMEDOUT), .writeFailed(errno: ETIMEDOUT)])
        try await session.answer(R.approval, with: allow)
        #expect(transport.writes.map(\.id) == Array(repeating: Self.journaledAnswerId(), count: 3))
        #expect(transport.written == [["id": 0, "result": ["decision": "accept"]]])
        await session.detach()
    }

    @Test func aWriteThatKeepsTimingOutFailsTheCallAndNeverStopsTheProcess() async throws {
        let log = CodexLog()
        let (session, transport) = D.make(replay: R.replay(Self.open), log: log)
        let events = CodexEvents(session.events)
        try await session.start()
        transport.failWrites(Array(repeating: .writeFailed(errno: ETIMEDOUT), count: 3))
        await #expect(throws: AgentFailure.timedOut("write")) { try await session.answer(R.approval, with: allow) }
        #expect(transport.writes.count == 3 && transport.written.isEmpty)
        // The session goes on, and the request is shown again.
        #expect(transport.stopCalls == 0 && transport.detachCalls == 0)
        #expect(await events.wait { $0.compactMap(\.codexApproval).count == 2 })
        #expect(!D.warnings(events.all).contains(CodexSession.unresponsiveWarning))
        // The write may have landed: only the same answer is taken, and it goes out under the same id.
        await #expect(throws: AgentFailure.refused("answer pending")) { try await session.answer(R.approval, with: .deny(message: nil)) }
        #expect(transport.writes.count == 3)
        try await session.answer(R.approval, with: allow)
        #expect(transport.writes.map(\.id) == Array(repeating: Self.journaledAnswerId(), count: 4))
        await #expect(throws: AgentFailure.refused("already answered")) { try await session.answer(R.approval, with: allow) }
        #expect(log.lines.count { $0.hasSuffix("write repeated: answer") } == 2)
        await session.detach()
    }

    @Test func aRequestThatIsWithdrawnForgetsTheAnswerThatWasPending() async throws {
        let (session, transport) = D.make(replay: Self.open)
        let events = CodexEvents(session.events)
        try await session.start()
        transport.failWrites([.notRunning])
        await #expect(throws: AgentFailure.notRunning) { try await session.answer(R.approval, with: allow) }
        // Codex closes the request, and asks again under the same id: any answer fits the new one.
        transport.live.feed(Self.note("serverRequest/resolved", ["threadId": .string(H.thread), "requestId": 0]))
        transport.live.feed(Self.ask(0, command: "pwd"))
        #expect(await events.wait { $0.compactMap(\.codexApproval).count == 3 })
        try await session.answer(R.approval, with: .deny(message: nil))
        #expect(transport.written == [["id": 0, "result": ["decision": "decline"]]])
        await session.detach()
    }

    @Test func aRefusedWriteSaysWhyAndLeavesAnyAnswerOpen() async throws {
        let (session, transport) = D.make(replay: Self.open)
        try await session.start()
        transport.failWrites([.writeFailed(errno: EDQUOT)])
        await #expect(throws: AgentFailure.refused("journal full")) { try await session.answer(R.approval, with: allow) }
        // Nothing reached the process: another answer is as good as the first.
        try await session.answer(R.approval, with: .deny(message: nil))
        #expect(transport.written == [["id": 0, "result": ["decision": "decline"]]])
        await session.detach()
    }

    @Test func eachTransportFailureHasItsMeaning() {
        let cases: [(TransportFailure, AgentFailure)] = [
            (.writeFailed(errno: ETIMEDOUT), .timedOut("write")), (.writeFailed(errno: EALREADY), .timedOut("write")),
            (.writeFailed(errno: ENOSPC), .refused("disk full")), (.writeFailed(errno: EDQUOT), .refused("journal full")),
            (.writeFailed(errno: EPIPE), .refused("input closed")), (.writeFailed(errno: EAGAIN), .refused("not reading")),
            (.writeFailed(errno: EIO), .refused("write failed")), (.lineTooLong(bytes: 9), .refused("line too long")),
            (.notRunning, .notRunning), (.spawnFailed(errno: 1), .notRunning),
        ]
        for (failure, meaning) in cases {
            #expect(CodexSession.failure(ofWrite: failure) == meaning, "\(failure)")
        }
    }

    @Test func theSessionSetsNoShorterDeadlineThanTheTransport() async throws {
        // The clock is an hour on while the write waits in the transport: no deadline passes.
        let clock = CodexSetClock(R.hostTime)
        let (session, transport) = try await D.launched(clock: clock, writeTimeout: .milliseconds(20))
        transport.holdWrites()
        let sending = Task { try await session.send(codexInput("go")) }
        #expect(await codexEventually { transport.heldWriteCount == 1 })
        clock.set(R.hostTime.addingTimeInterval(3_600))
        try await Task.sleep(for: .milliseconds(150))
        transport.releaseWrites()
        #expect(try await sending.value == .startedTurn)
        #expect(transport.stopCalls == 0)
        await session.detach()
    }

    @Test func aRequestsDeadlineRunsFromWhenItWasWritten() async throws {
        let clock = CodexSetClock(R.hostTime)
        let (session, transport) = try await D.launched(clock: clock)
        transport.live.silence()
        let sending = Task { await D.failure { _ = try await session.send(codexInput("go")) } }
        #expect(await codexEventually { transport.written.last?["method"] == "turn/start" })
        clock.set(R.hostTime.addingTimeInterval(31))
        #expect(await sending.value == .timedOut("turn/start"))
        await session.detach()
    }

    @Test func aWriteLostWithTheLinkMayStillHaveLanded() async throws {
        let (session, transport) = try await D.launched()
        let events = CodexEvents(session.events)
        transport.failWrites([.notRunning])
        await #expect(throws: AgentFailure.notRunning) { _ = try await session.send(codexInput("go", id: R.message)) }
        #expect(transport.writes.last?.id == R.message)
        #expect(await session.mayHaveLanded(.notRunning))
        #expect(await session.mayHaveLanded(.timedOut("write")))
        #expect(!(await session.mayHaveLanded(.refused("disk full"))))
        // The line did land: the turn that begins is still the user's.
        transport.live.feed(Self.turnStart("turn-1"))
        transport.live.feed(Self.turnEnd())
        #expect(await events.wait { $0.contains(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false))) })
        await session.detach()
        // A process of the host's own that is gone took nothing with it.
        let (plain, _, _, _) = try await CodexHandTransport.started()
        #expect(!(await plain.mayHaveLanded(.notRunning)))
        _ = await plain.stop()
    }

    @Test func aSteerThatFindsNoTurnStartsOneUnderAnotherId() async throws {
        let (session, transport) = D.make(replay: Self.midTurn)
        try await session.start()
        transport.live.onWrite { line in
            guard line["method"] == "turn/steer", let id = line["id"] else { return nil }
            transport.live.feed(["id": id, "error": ["code": -32_600, "message": "no active turn to steer"]])
            return nil
        }
        transport.live.silence()
        let sending = Task { try await session.send(codexInput("go", id: R.message)) }
        #expect(await codexEventually { transport.writes.count == 2 })
        // The steer went out under the message's id; the start is another line, so another id.
        #expect(transport.writes.map(\.line["method"]) == ["turn/steer", "turn/start"])
        #expect(transport.writes.map(\.id) == [R.message, CodexSession.derivedId("start", R.message.uuidString.lowercased(), "")])
        transport.live.feed(["id": 27, "result": ["turn": ["id": "turn-2"]]])
        #expect(try await sending.value == .startedTurn)
        await session.detach()
    }

    // MARK: Letting go

    @Test func detachingEndsTheSessionAndNothingElse() async throws {
        let (session, transport) = D.make(replay: Self.open)
        try await session.start()
        await session.detach()
        await session.detach()
        let events = await R.allEvents(session)
        // No exit, and nothing interrupted, withdrawn or written: the process runs on.
        #expect(!events.contains { D.isExit($0) || D.isTurnEnd($0) || $0 == .approvalCancelled(R.approval) })
        #expect(D.warnings(events).isEmpty)
        #expect(transport.detachCalls == 1 && transport.stopCalls == 0 && transport.writes.isEmpty)
        await #expect(throws: AgentFailure.notRunning) { _ = try await session.send(codexInput("go")) }
        // Stopping afterwards stops nothing and proves nothing.
        #expect(await session.stop() == CodexSession.lostExit)
        #expect(transport.stopCalls == 0)
    }

    @Test func aCallThatWaitsFailsWhenTheSessionLetsGo() async throws {
        let (session, transport) = D.make(replay: Self.midTurn)
        try await session.start()
        transport.live.silence()
        let sending = Task { await D.failure { _ = try await session.send(codexInput("more")) } }
        let waiting = Task { await D.failure { _ = try await session.send(codexInput("and more")) } }
        #expect(await codexEventually { transport.writes.count == 1 })
        await session.detach()
        #expect(await sending.value == .notRunning)
        #expect(await waiting.value == .notRunning)
    }

    @Test func aProcessOfTheHostsOwnCannotBeLetGoOf() async throws {
        let (session, transport, events, _) = try await CodexHandTransport.started()
        await session.detach()
        await events.waitForEnd()
        #expect(transport.stopCalls == 1)
        #expect(events.all.last == .exited(CodexHandTransport.stoppedExit))
        #expect(await session.brokerFailure() == nil)
        #expect(!(await session.checkpoint()))
    }

    @Test func aConsumerThatGoesAwayLetsGoOfAProcessUnderABroker() async throws {
        let (session, transport) = D.make(replay: Self.open)
        let events = CodexEvents(session.events)
        try await session.start()
        #expect(await events.wait { !$0.compactMap(\.codexApproval).isEmpty })
        events.cancel()
        #expect(await codexEventually { transport.detachCalls == 1 })
        #expect(transport.stopCalls == 0 && transport.writes.isEmpty)
    }

    // MARK: A stream that ends without an exit

    @Test func aLostBrokerIsNotAnExit() async throws {
        let (session, transport) = D.make(replay: Self.open)
        try await session.start()
        #expect(await session.brokerFailure() == nil)
        transport.dropLink(.unreachable)
        let events = await R.allEvents(session)
        // The user is told; nothing says the process ended, and its request is not withdrawn.
        #expect(events.last == .notice(.warning("broker-lost")))
        #expect(!events.contains { D.isExit($0) || D.isTurnEnd($0) || $0 == .approvalCancelled(R.approval) })
        await #expect(throws: AgentFailure.notRunning) { _ = try await session.send(codexInput("go")) }
        #expect(transport.stopCalls == 0)
        #expect(await session.brokerFailure() == .unreachable)
        // A stop afterwards lets go of nothing twice.
        #expect(await session.stop() == CodexSession.lostExit)
    }

    @Test func aStreamThatEndsWithNoFailureSaysNothing() async throws {
        let (session, transport) = try await D.launched()
        transport.dropLink(nil)
        let events = await R.allEvents(session)
        #expect(!D.warnings(events).contains("broker-lost") && !events.contains { D.isExit($0) })
    }

    @Test func aStopThatGetsNoExitProvesNothing() async throws {
        let (session, transport) = D.make(replay: "codex/journal-answered-approval")
        try await session.start()
        transport.ignoreStops()
        // The value says nothing; the events hold no exit, and say the broker was lost.
        #expect(await session.stop() == CodexSession.lostExit)
        let events = await R.allEvents(session)
        #expect(!events.contains { D.isExit($0) })
        #expect(events.last == .notice(.warning("broker-lost")))
    }

    @Test func aStopThatGetsItsExitEndsTheSessionAsEver() async throws {
        let (session, transport) = D.make(replay: Self.open)
        transport.live.silence()
        try await session.start()
        #expect(await session.stop() == CodexHandTransport.stoppedExit)
        #expect(transport.stopCalls == 1 && transport.detachCalls == 0)
        #expect(await R.allEvents(session).suffix(3).map { D.isExit($0) || D.isTurnEnd($0) || $0 == .approvalCancelled(R.approval) } == [true, true, true])
        // Letting go afterwards changes nothing.
        await session.detach()
        #expect(transport.detachCalls == 0)
    }

    @Test func aBrokerThatRecordedNoExitIsLostNotEnded() async throws {
        // `.gone`: the stream ends with a crash that means "no exit was recorded".
        let (session, transport) = D.make(replay: Self.open)
        try await session.start()
        transport.fail(with: .gone)
        transport.live.end(CodexSession.lostExit)
        let events = await R.allEvents(session)
        #expect(events.last == .notice(.warning("broker-lost")))
        #expect(!events.contains { D.isExit($0) || D.isTurnEnd($0) || $0 == .approvalCancelled(R.approval) })
    }

    @Test func aBrokerThatIsGoneAndRecordedTheExitEndsTheSession() async throws {
        let recorded = AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "")
        let (session, transport) = D.make(replay: Self.open)
        try await session.start()
        transport.fail(with: .gone)
        transport.live.end(recorded)
        let events = await R.allEvents(session)
        #expect(events.last == .exited(recorded) && events.contains(.approvalCancelled(R.approval)))
        #expect(!D.warnings(events).contains("broker-lost"))
        // The same crash from a broker that is there is an exit too.
        let (other, there) = D.make(replay: Self.midTurn)
        try await other.start()
        there.live.end(CodexSession.lostExit)
        #expect(await R.allEvents(other).last == .exited(CodexSession.lostExit))
    }

    // MARK: A restore that fails

    @Test func aRestoreThatFailsLeavesTheProcessRunning() async {
        let whole = R.replay(Self.midTurn).records
        let old = whole.map { $0.seq == 2 ? R.record(2, .agentToHost, ["id": 1, "result": ["userAgent": "octopod/0.180.0"]]) : $0 }
        let cases: [(TransportReplay, Bool, PermissionMode, AgentFailure)] = [
            (TransportReplay(records: [], gaps: [1...9], exit: nil), true, .rules, .handshakeFailed("journal has no handshake")),
            (TransportReplay(records: old, gaps: [], exit: nil), true, .rules,
             .versionUnsupported(found: "0.180.0", supported: CodexVersionGate.supported)),
            // A writable thread under a spec that no longer trusts the folder.
            (R.replay(Self.midTurn), false, .rules, .handshakeFailed("unexpected sandbox")),
            (R.replay("codex/journal-idle"), false, .bypass, .refused(CodexSession.untrustedFolder)),
        ]
        for (replay, trusted, mode, failure) in cases {
            let (session, transport) = D.make(replay: replay, folderTrusted: trusted, mode: mode)
            await #expect(throws: failure) { try await session.start() }
            // That this host cannot restore it is no reason to end a turn that may be running.
            #expect(transport.stopCalls == 0 && transport.detachCalls == 1, "\(failure)")
            #expect(transport.writes.isEmpty && transport.pins.isEmpty)
            #expect(!(await R.allEvents(session)).contains { D.isExit($0) })
            await #expect(throws: AgentFailure.self) { _ = try await session.send(codexInput("go")) }
        }
        let other = "00000000-0000-4000-8000-0000000000ff"
        let (session, transport) = D.make(replay: R.replay(Self.midTurn), conversation: .resume(id: other))
        await #expect(throws: AgentFailure.handshakeFailed("thread mismatch")) { try await session.start() }
        #expect(transport.stopCalls == 0 && transport.detachCalls == 1)
    }

    @Test func onlyAnApiKeyOrASandboxNobodyLaunchedStopsAProcessThatWasRunning() async throws {
        let whole = R.replay(Self.midTurn).records
        let billed = whole.map { $0.seq == 5 ? R.record(5, .agentToHost, ["id": 2, "result": ["account": ["type": "apiKey"]]]) : $0 }
        let switched = R.replay(Self.midTurn, then: [(.agentToHost, Self.note("account/updated", ["authMode": "apikey"]))])
        let opened = try JSONDecoder().decode(JSONValue.self, from: whole[8].line)
        let wide = whole.map { $0.seq == 9 ? R.record(9, .agentToHost, ["id": 4, "result": [
            "thread": opened["result"]?["thread"] ?? .null, "model": "gpt-6.2-astra", "sandbox": ["type": "dangerFullAccess"],
        ]]) : $0 }
        let cases: [(TransportReplay, AgentFailure)] = [
            (TransportReplay(records: billed, gaps: [], exit: nil), .apiKeyInUse), (switched, .apiKeyInUse),
            (TransportReplay(records: wide, gaps: [], exit: nil), .refused("sandbox not launched")),
        ]
        for (replay, failure) in cases {
            let (session, transport) = D.make(replay: replay)
            transport.live.silence()
            await #expect(throws: failure) { try await session.start() }
            #expect(transport.stopCalls == 1 && transport.detachCalls == 0, "\(failure)")
            // The stream was read to its end: the exit is one that was seen.
            #expect(await R.allEvents(session).last == .exited(CodexHandTransport.stoppedExit))
            await #expect(throws: failure) { _ = try await session.send(codexInput("go")) }
        }
        for failure in [AgentFailure.handshakeFailed("unexpected sandbox"), .timedOut("replay"), .notRunning, .refused(CodexSession.untrustedFolder)] {
            #expect(!CodexSession.mustStop(failure))
        }
    }

    @Test func aLaunchThatFailsItsHandshakeIsStopped() async throws {
        // This host launched it, and nobody else will ever drive it.
        let (session, transport) = D.make(replay: nil)
        transport.live.silence()
        let starting = Task { await D.failure { try await session.start() } }
        #expect(await codexEventually { transport.writes.count == 1 })
        transport.live.feed(["id": 1, "result": ["userAgent": "octopod/0.180.0"]])
        #expect(await starting.value == .versionUnsupported(found: "0.180.0", supported: CodexVersionGate.supported))
        #expect(transport.stopCalls == 1 && transport.detachCalls == 0)
        #expect(transport.pins.isEmpty)
    }

    @Test func aBrokerThatWasNeverReachedIsNotShakenHandsWith() async {
        let (session, transport) = D.make(replay: nil)
        transport.fail(with: .unreachable)
        await #expect(throws: AgentFailure.launchFailed("broker")) { try await session.start() }
        // Nothing is known about the process: nothing is written or stopped.
        #expect(transport.writes.isEmpty && transport.stopCalls == 0 && transport.detachCalls == 1)
        #expect(await R.allEvents(session).isEmpty)
    }

    @Test func theBrokersReplayIsWaitedForAsLongAsItsTransportTakes() async throws {
        // The session's request timeout is 20 ms; the transport's own bounds are longer.
        let (session, transport) = D.make(replay: R.replay(Self.midTurn), held: true, timeout: .milliseconds(20))
        let starting = Task { try await session.start() }
        #expect(await codexEventually { transport.inner.replayCalls == 1 })
        try await Task.sleep(for: .milliseconds(150))
        transport.inner.release()
        try await starting.value
        #expect(await session.currentTurnId == "turn-1")
        await session.detach()
    }

    @Test func aStopWhileTheBrokersReplayIsAwaitedStands() async {
        let (session, transport) = D.make(replay: R.replay(Self.midTurn), held: true)
        let starting = Task { await D.failure { try await session.start() } }
        #expect(await codexEventually { transport.inner.replayCalls == 1 })
        _ = await session.stop()
        #expect(await starting.value == .handshakeFailed("process ended"))
        #expect(transport.writes.isEmpty && transport.pins.isEmpty)
    }

    // MARK: The pin

    @Test func theHandshakeIsPinnedAfterALaunchWhereTheCatalogEnds() async throws {
        let (session, transport) = try await D.launched(at: 17)
        #expect(transport.pins == [17])
        // `catalog` was emitted by then: the pin holds the reads it is made of.
        await session.detach()
        #expect(await R.allEvents(session).contains(where: CodexLaunch.endsHandshake))
    }

    @Test func theHandshakeIsPinnedAgainOnEveryRestore() async throws {
        // Record 18 is the answer to the last read of the start.
        for fixture in [Self.midTurn, Self.open, "codex/journal-answered-approval"] {
            let (session, transport) = D.make(replay: fixture)
            try await session.start()
            #expect(transport.pins == [18], "\(fixture)")
            await session.detach()
        }
        // Without that answer the handshake ends before the first request of the started session.
        let cut = TransportReplay(records: R.replay(Self.midTurn).records.filter { $0.seq != 18 }, gaps: [18...18], exit: nil)
        let (unanswered, early) = D.make(replay: cut)
        try await unanswered.start()
        #expect(early.pins == [18])
        await unanswered.detach()
        // A journal that ends inside the handshake is pinned to its end.
        let (short, head) = D.make(replay: TransportReplay(records: R.head(Self.midTurn, 11), gaps: [], exit: nil))
        try await short.start()
        #expect(head.pins == [11])
        await short.detach()
        // A journal that holds an exit is pinned and read no more.
        let (dead, ended) = D.make(replay: "codex/journal-exited")
        try await dead.start()
        #expect(ended.pins.isEmpty)
    }

    // MARK: Cutting the journal

    @Test func theJournalIsCutAtTheLastPlaceOfRest() async throws {
        // The journal ends at a session at rest, record 27.
        let (session, transport) = D.make(replay: "codex/journal-answered-approval")
        try await session.start()
        // Nobody has taken the events yet: a crash now would lose them, so nothing is cut.
        #expect(!(await session.checkpoint()))
        let events = CodexEvents(session.events)
        #expect(await events.wait { $0.contains(where: D.isTurnEnd) })
        #expect(await codexEventually { await session.checkpoint() })
        #expect(transport.checkpoints == [27])
        #expect(!(await session.checkpoint()))
        // A turn runs and ends at record 31: the next place of rest.
        _ = try await session.send(codexInput("go"))
        #expect(!(await session.checkpoint()))
        transport.move(to: 31)
        transport.live.feed(Self.turnEnd())
        #expect(await events.wait { $0.count(where: D.isTurnEnd) == 2 })
        #expect(await codexEventually { await session.checkpoint() })
        #expect(transport.checkpoints == [27, 31])
        await session.detach()
        #expect(!(await session.checkpoint()))
    }

    @Test func aSessionThatIsNotAtRestIsNotCut() async throws {
        // A turn runs; a request is open.
        for fixture in [Self.midTurn, Self.open] {
            let (session, transport) = D.make(replay: fixture)
            let events = CodexEvents(session.events)
            try await session.start()
            #expect(await events.wait { $0.contains(.turnStarted(id: "turn-1")) })
            try await Task.sleep(for: .milliseconds(20))
            #expect(!(await session.checkpoint()) && transport.checkpoints.isEmpty, "\(fixture)")
            await session.detach()
        }
    }

    @Test func nothingIsCutWhileSomethingWrittenHasNoAnswer() async throws {
        // At rest, and then: a refusal is owed, a message was written whose turn has not
        // begun, a request of an earlier host has no answer.
        let owed: JSONValue = ["id": 5, "method": "execCommandApproval", "params": [:]]
        let asked: JSONValue = ["id": 30, "method": "thread/read", "params": [:]]
        let idle = "codex/journal-answered-approval"
        let cases: [(JournalRecord.Direction, JSONValue)] = [(.agentToHost, owed), (.hostToAgent, asked)]
        for extra in cases {
            let (session, transport) = D.make(replay: R.replay(idle, then: [extra]))
            transport.holdWrites()
            let events = CodexEvents(session.events)
            try await session.start()
            #expect(await events.wait { $0.contains(where: D.isTurnEnd) })
            try await Task.sleep(for: .milliseconds(20))
            #expect(!(await session.checkpoint()) && transport.checkpoints.isEmpty)
            await session.detach()
        }
        let (session, transport) = D.make(replay: idle)
        let events = CodexEvents(session.events)
        try await session.start()
        #expect(await events.wait { $0.contains(where: D.isTurnEnd) })
        transport.live.silence()
        let sending = Task { await D.failure { _ = try await session.send(codexInput("go")) } }
        #expect(await codexEventually { transport.writes.count == 1 })
        #expect(!(await session.checkpoint()) && transport.checkpoints.isEmpty)
        await session.detach()
        #expect(await sending.value == .notRunning)
    }

    @Test func aFullJournalIsCutWhileItStaysFullAndNeverPastAnOpenRequest() async throws {
        // At rest at record 27: a full journal is cut there first, and nothing is said.
        let (session, transport) = D.make(replay: "codex/journal-answered-approval")
        let events = CodexEvents(session.events)
        try await session.start()
        transport.degrade.yield(.journalFull)
        #expect(await codexEventually { transport.checkpoints == [27] })
        // Still full, and a turn runs: every line that is read is cut behind, and the user is told once.
        _ = try await session.send(codexInput("go"))
        transport.move(to: 31)
        transport.live.feed(Self.note("warning", ["message": "one"]))
        #expect(await codexEventually { transport.checkpoints == [27, 31] })
        // A request opens at record 33: nothing at or after it is cut while it is open.
        transport.move(to: 33)
        transport.live.feed(Self.ask(4))
        #expect(await codexEventually { transport.checkpoints == [27, 31, 32] })
        transport.move(to: 36)
        transport.live.feed(Self.note("warning", ["message": "two"]))
        #expect(await events.wait { $0.contains(.notice(.warning("two"))) })
        #expect(transport.checkpoints == [27, 31, 32])
        // Answered: the next line is cut behind again.
        try await session.answer(AgentRequestID(raw: "4"), with: allow)
        transport.move(to: 38)
        transport.live.feed(Self.note("warning", ["message": "three"]))
        #expect(await codexEventually { transport.checkpoints == [27, 31, 32, 38] })
        #expect(D.warnings(events.all).count { $0 == "journal-cut" } == 1)
        // The journal has room again: lines are no longer cut behind.
        transport.degrade.yield(nil)
        transport.degrade.yield(.diskFull)
        transport.move(to: 40)
        transport.live.feed(Self.note("warning", ["message": "four"]))
        #expect(await events.wait { $0.contains(.notice(.warning("four"))) })
        try await Task.sleep(for: .milliseconds(20))
        #expect(transport.checkpoints == [27, 31, 32, 38])
        // After the session let go, a full journal is no longer its to cut.
        await session.detach()
        await session.degraded(.journalFull)
        #expect(transport.checkpoints == [27, 31, 32, 38])
    }

    @Test func aRequestThatIsOpenInTheJournalHoldsTheCutBack() async throws {
        // Record 23 is the open request: a full journal is cut up to record 22 and no further.
        let (session, transport) = D.make(replay: Self.open)
        try await session.start()
        transport.degrade.yield(.journalFull)
        #expect(await codexEventually { transport.checkpoints == [22] })
        let events = CodexEvents(session.events)
        #expect(await events.wait { D.warnings($0).contains("journal-cut") })
        await session.detach()
    }

    // MARK: Lines the stream skips

    @Test func aLiveGapIsCountedAndSaysNothing() async throws {
        let log = CodexLog()
        let (session, transport) = D.make(replay: R.replay(Self.midTurn), log: log)
        let events = CodexEvents(session.events)
        try await session.start()
        // The replay's own gap (numbers the fold covered), then one the live stream skipped.
        transport.skip.yield(3...4)
        transport.skip.yield(26...30)
        transport.live.feed(Self.note("warning", ["message": "after"]))
        #expect(await events.wait { $0.contains(.notice(.warning("after"))) })
        transport.live.end(AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: ""))
        await events.waitForEnd()
        #expect(!D.warnings(events.all).contains(CodexSession.incompleteHistoryWarning))
        #expect(log.lines.last?.contains(" gap=1 ") == true)
    }

    @Test func onlyTheMostRecentAnsweredRequestsAreRemembered() {
        var ids = CodexRecentIds(limit: 3)
        for id in ["a", "b", "b", "c", "d"] { ids.insert(id) }
        // Each once, oldest first, and the oldest is forgotten past the limit.
        #expect(ids.all == ["b", "c", "d"] && !ids.contains("a") && ids.contains("d"))
        ids.remove("c")
        ids.remove("never")
        #expect(ids.all == ["b", "d"] && !ids.contains("c"))
    }

    @Test func theSessionIsADurableAgentSession() async throws {
        let (session, transport) = D.make(replay: Self.midTurn)
        let durable: any DurableAgentSession = session
        try await durable.start()
        #expect(await durable.brokerFailure() == nil)
        #expect(!(await durable.checkpoint()))
        await durable.detach()
        #expect(transport.detachCalls == 1)
    }
}

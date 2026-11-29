import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// How a `CodexSession` ends, what it does with hostile or surplus output, and how it
/// holds a slow consumer's agent back.
@Suite(.timeLimit(.minutes(2))) struct CodexSessionLifecycleTests {
    typealias H = CodexHarness

    private static func isTurnEnd(_ event: AgentEvent) -> Bool {
        if case .turnEnded = event { true } else { false }
    }

    // MARK: The process ends

    @Test func endOfStreamClosesTheTurn() async throws {
        let command = CodexStep.note("item/started", ["item": CodexMapping.command("exec-1"), "threadId": .string(H.thread), "turnId": "turn-1"])
        let harness = try await H.started([], then: CodexStep.turnStarts() + [command, .exit(0, stderr: "")])
        #expect(try await harness.session.send(codexInput("sleep")) == .startedTurn)
        await harness.events.waitForEnd()
        let events = harness.events.all
        #expect(events.suffix(2) == [
            .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)),
            .exited(AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")),
        ])
        // The command that was running is closed, before the turn is.
        let closed = try #require(events.lastIndex { $0.codexToolCall?.status == .failed })
        #expect(closed == events.count - 3)
        await #expect(throws: AgentFailure.notRunning) { _ = try await harness.session.send(codexInput("more")) }
        #expect(harness.log.lines.last?.hasPrefix("codex session s1: exited: endOfStream lines: ") == true)
    }

    @Test func aCrashWithdrawsWhatWasOpenAndCleansTheStderrTail() async throws {
        let harness = try await H.started(["codex/crash"])
        _ = try await harness.session.send(codexInput("sleep"))
        await harness.events.waitForEnd()
        let events = harness.events.all
        let request = try #require(harness.events.approvals.first)
        #expect(events.contains(.approvalCancelled(request.id)))
        #expect(events.suffix(2) == [
            .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)),
            .exited(AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "thread panicked")),
        ])
        await #expect(throws: AgentFailure.notRunning) { try await harness.session.answer(request.id, with: .allow(scope: .once, switchMode: nil)) }
        #expect(!harness.written.contains { $0["result"] != nil })
        // `stop` after the end reports the same, cleaned exit and stops nothing twice.
        let exit = await harness.session.stop()
        #expect(exit == AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "thread panicked"))
        #expect(!harness.log.lines.joined().contains("panicked"))
    }

    /// The stream ending without `exited` is not the end's last word: the transport is asked.
    @Test func aStreamThatEndsWithoutAnExitKeepsTheTransportsExit() async throws {
        let (session, transport, events, _) = try await CodexHandTransport.started()
        _ = try await session.send(codexInput("go"))
        transport.end()
        await events.waitForEnd()
        #expect(events.all.suffix(2) == [
            .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .exited(CodexHandTransport.stoppedExit),
        ])
        #expect(transport.stopCalls == 1)
        await #expect(throws: AgentFailure.notRunning) { try await session.interrupt() }
        #expect(await session.stop() == CodexHandTransport.stoppedExit)
    }

    /// Lines the broker lost at the end are part of the exit, in the event and in what `stop` returns.
    @Test func linesLostAtTheEndAreReported() async throws {
        let (session, transport, events, _) = try await CodexHandTransport.started()
        let lossy = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "\u{1B}[31mjournal full", lost: 7)
        transport.end(lossy)
        await events.waitForEnd()
        let cleaned = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "journal full", lost: 7)
        #expect(events.all.last == .exited(cleaned))
        #expect(await session.stop() == cleaned)
        #expect(cleaned.lost == 7)
    }

    // MARK: Stop

    @Test func stopEndsAnIdleSessionWithoutAnInterrupt() async throws {
        let harness = try await H.started()
        let exit = await harness.session.stop()
        #expect(exit == ScriptedTransport.requestedExit)
        #expect(await harness.session.stop() == exit)
        #expect(harness.transport.inner.stopCalls == 1)
        #expect(!harness.methods.contains("turn/interrupt"))
        await harness.events.waitForEnd()
        #expect(harness.events.all.last == .exited(exit))
        #expect(!harness.events.all.contains(where: Self.isTurnEnd))
    }

    @Test func stopBeforeStartEndsTheSessionForGood() async {
        let harness = H.make(H.trustedStart)
        #expect(await harness.session.stop() == ScriptedTransport.requestedExit)
        await harness.events.waitForEnd()
        #expect(harness.events.all == [.exited(ScriptedTransport.requestedExit)])
        await #expect(throws: AgentFailure.refused("already started")) { try await harness.session.start() }
        #expect(harness.methods.isEmpty)
    }

    @Test func stopInterruptsARunningTurnAndWaitsForItsEnd() async throws {
        let harness = try await H.started(["codex/interrupt"])
        _ = try await harness.session.send(codexInput("sleep"))
        let exit = await harness.session.stop()
        #expect(harness.lastAsked?["method"] == "turn/interrupt")
        #expect(harness.lastAsked?["params"] == ["threadId": .string(H.thread), "turnId": "turn-1"])
        await harness.events.waitForEnd()
        // The turn ended by itself, before the process was stopped.
        #expect(harness.events.all.suffix(2) == [.turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .exited(exit)])
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
    }

    /// The clock stands still and nothing answers: real time bounds the wait, and the
    /// transport is stopped all the same.
    @Test func stopDoesNotWaitForeverForATurnThatNeverEnds() async throws {
        let harness = try await H.started([], then: CodexStep.turnStarts() + [CodexStep.expect("turn/interrupt")], stopWait: .milliseconds(80))
        _ = try await harness.session.send(codexInput("sleep"))
        let exit = await harness.session.stop()
        #expect(exit == ScriptedTransport.requestedExit)
        #expect(harness.methods.last == "turn/interrupt")
        #expect(harness.transport.inner.stopCalls == 1)
        await harness.events.waitForEnd()
        #expect(harness.events.all.suffix(2) == [.turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .exited(exit)])
    }

    @Test func stopIsNotHeldByAnInterruptWhoseWriteNeverReturns() async throws {
        let harness = try await H.started([], then: CodexStep.turnStarts(), stopWait: .milliseconds(80))
        _ = try await harness.session.send(codexInput("sleep"))
        harness.transport.hang { $0["method"] == "turn/interrupt" }
        let exit = await harness.session.stop()
        #expect(exit == ScriptedTransport.requestedExit)
        #expect(harness.transport.inner.stopCalls == 1)
        #expect(!harness.methods.contains("turn/interrupt"))
    }

    /// After `stop()` began a reading consumer still gets everything: the closing of the
    /// running command, the withdrawn approval, the turn's end and the exit.
    @Test func afterStopBeganAReadingConsumerStillGetsTheTurnsEnd() async throws {
        let (session, transport, events, _) = try await CodexHandTransport.started()
        _ = try await session.send(codexInput("sleep"))
        transport.feed(["method": "item/started", "params": ["item": CodexMapping.command("exec-1"), "turnId": "turn-1"]])
        transport.feed(["id": 0, "method": "item/commandExecution/requestApproval", "params": [
            "threadId": .string(H.thread), "turnId": "turn-1", "itemId": "exec-1", "command": "sleep 60", "cwd": .string(H.cwd),
        ]])
        await events.wait { !$0.compactMap(\.codexApproval).isEmpty }
        let before = events.all.count
        _ = await session.stop()
        await events.waitForEnd()
        let after = Array(events.all.dropFirst(before))
        #expect(after.count == 5)
        #expect(after.first?.codexToolCall?.status == .failed)
        // The hand transport's exit says two lines were lost: that is told before the exit.
        #expect(after.dropFirst() == [
            .approvalCancelled(AgentRequestID(raw: "0")), .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)),
            .notice(.warning(CodexSession.incompleteHistoryWarning)), .exited(CodexHandTransport.stoppedExit),
        ])
    }

    /// With a consumer that does not read, the queue is full when `stop()` begins: streamed
    /// text and rows are then left out and counted, and everything else is still kept.
    @Test func afterStopBeganAFullQueueTakesNoMoreTextOrRows() async throws {
        let transport = CodexHandTransport()
        let log = CodexLog()
        let session = CodexSession(spec: H.spec(), transport: transport, clock: { CodexMapping.t0 }, log: { log.add($0) })
        try await session.start()
        _ = try await session.send(codexInput("go"))
        let limit = CodexSession.maxQueuedEvents
        for index in 0..<(limit + 50) {
            transport.feed(["method": "item/agentMessage/delta", "params": ["itemId": "msg-1", "delta": .string("d\(index)")]])
        }
        transport.feed(["method": "item/started", "params": ["item": CodexMapping.command("exec-1"), "turnId": "turn-1"]])
        transport.feed(["method": "item/completed", "params": ["item": ["type": "agentMessage", "id": "msg-2", "text": "late"], "turnId": "turn-1"]])
        transport.feed(["id": 0, "method": "item/commandExecution/requestApproval", "params": [
            "threadId": .string(H.thread), "turnId": "turn-1", "itemId": "exec-1", "command": "sleep 60", "cwd": .string(H.cwd),
        ]])
        transport.feed(["method": "warning", "params": ["message": "careful"]])
        #expect(await codexEventually { session.queue.waitingWriters == 1 })
        _ = await session.stop()
        let events = CodexEvents(session.events)
        await events.waitForEnd()
        let tail = Array(events.all.dropFirst(limit))
        // The deltas that did not fit, the running command's row and the late message were left out.
        #expect(!tail.contains { if case .textDelta = $0 { true } else { false } })
        #expect(!tail.contains { $0.codexItem?.id == "msg-2" })
        #expect(tail.compactMap(\.codexToolCall).map(\.status) == [.failed])
        #expect(tail.contains { $0.codexApproval != nil })
        #expect(tail.contains(.notice(.warning("careful"))))
        #expect(tail.suffix(4) == [
            .approvalCancelled(AgentRequestID(raw: "0")), .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)),
            .notice(.warning(CodexSession.incompleteHistoryWarning)), .exited(CodexHandTransport.stoppedExit),
        ])
        // Every delta is either delivered or counted as left out, with the two rows.
        let delivered = events.all.filter { if case .textDelta = $0 { true } else { false } }.count
        #expect(delivered < limit)
        #expect(log.lines.last?.contains("dropped-after-stop=\(limit + 50 - delivered + 2) ") == true)
    }

    @Test func aConsumerThatCancelsTakesTheProcessWithIt() async throws {
        let harness = try await H.started()
        harness.events.cancel()
        #expect(await codexEventually { harness.transport.inner.stopCalls >= 1 })
        #expect(await codexEventually { await harness.session.phase == .ended })
        #expect(harness.session.queue.count == 0)
    }

    // MARK: Output Octopod does not read

    @Test func linesThatAreNotJSONRPCAreCountedAndNeverFatal() async throws {
        let (session, transport, events, log) = try await CodexHandTransport.started()
        transport.feed("just text")
        transport.feed(["id": 999, "result": [:]])
        transport.feed(["id": "abc", "result": [:]])
        transport.feed(["id": .null, "error": ["code": -32_700, "message": "parse error \u{1B}[31m"]])
        transport.feed(["method": "thread/unknownThing", "params": ["x": 1]])
        transport.feed(["method": 7])
        transport.feed(["id": 1, "result": ["late": true]])
        transport.feed(["method": "turn/started", "params": ["turn": ["id": "turn-1"]]])
        await events.wait { $0.contains(.turnStarted(id: "turn-1")) }
        // None of that became an event or an answer.
        #expect(events.all.count == 5, "the policy, ready, metrics, catalog and the turn: \(events.all)")
        #expect(!transport.written.contains { $0["method"] == nil })
        _ = await session.stop()
        let summary = try #require(log.lines.last)
        #expect(summary.contains("error-without-id=1")); #expect(summary.contains("undecodable=2")); #expect(summary.contains("unexpected-response=3"))
        // The unknown one, the turn's start, and its end when `stop` interrupted it.
        #expect(summary.contains("notification=3"))
        #expect(!log.lines.joined().contains("parse error")); #expect(!log.lines.joined().contains("unknownThing"))
    }

    @Test func anOversizedLineIsSaidAndTheSessionGoesOn() async throws {
        let lines: [AgentScript.Step] = [.oversized(bytes: 9 << 20, delayMs: 0), .oversized(bytes: -5, delayMs: 0)]
        let harness = try await H.started([], then: lines + CodexStep.turnStarts() + [CodexStep.turnEnds()])
        #expect(try await harness.session.send(codexInput("go")) == .startedTurn)
        await harness.events.wait { $0.contains(where: Self.isTurnEnd) }
        // The first line that is gone also says that the history is incomplete, once.
        #expect(harness.events.notices.prefix(3) == [.oversizedLine(9 << 20), .warning(CodexSession.incompleteHistoryWarning), .oversizedLine(0)])
        _ = await harness.session.stop()
        #expect(harness.log.lines.last?.contains("oversized=2") == true)
    }

    @Test func hookFailuresAreQuietWarningsAndNeverConversationText() async throws {
        let (session, transport, events, _) = try await CodexHandTransport.started()
        _ = try await session.send(codexInput("go"))
        transport.feed(["method": "hook/started", "params": ["run": ["eventName": "stop"]]])
        transport.feed(["method": "hook/completed", "params": ["run": [
            "eventName": "stop", "status": "failed", "entries": [["kind": "error", "text": "SECRET hook output"]],
        ]]])
        await events.wait { !$0.filter { if case .notice = $0 { true } else { false } }.isEmpty }
        #expect(events.notices == [.warning("hook-failed: stop")])
        #expect(!String(describing: events.all).contains("SECRET"))
        _ = await session.stop()
    }

    // MARK: A slow consumer

    @Test func aConsumerThatDoesNotReadHoldsTheAgentBack() async throws {
        let transport = CodexHandTransport()
        let session = CodexSession(spec: H.spec(), transport: transport, clock: { CodexMapping.t0 }, log: { _ in })
        try await session.start()
        let limit = CodexSession.maxQueuedEvents
        let surplus = 500
        for index in 0..<(limit + surplus) {
            transport.feed(["method": "item/agentMessage/delta", "params": ["itemId": "msg-1", "delta": .string("d\(index) ")]])
        }
        // The session stops taking lines once `limit` events wait: the rest stay in the transport.
        #expect(await codexEventually { session.queue.waitingWriters == 1 })
        #expect(session.queue.count == limit)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(session.queue.count == limit)
        // Once the consumer reads, everything arrives, in order.
        let events = CodexEvents(session.events)
        let deltas: @Sendable ([AgentEvent]) -> [String] = { all in
            all.compactMap { if case .textDelta(_, let text) = $0 { text } else { nil } }
        }
        await events.wait { deltas($0).count == limit + surplus }
        #expect(deltas(events.all) == (0..<(limit + surplus)).map { "d\($0) " })
        _ = await session.stop()
    }

    @Test func stopDoesNotWaitForAConsumerThatDoesNotRead() async throws {
        let transport = CodexHandTransport()
        let session = CodexSession(spec: H.spec(), transport: transport, clock: { CodexMapping.t0 }, log: { _ in })
        try await session.start()
        for index in 0..<(CodexSession.maxQueuedEvents + 100) {
            transport.feed(["method": "item/agentMessage/delta", "params": ["itemId": "msg-1", "delta": .string("d\(index)")]])
        }
        #expect(await codexEventually { session.queue.waitingWriters == 1 })
        let exit = await session.stop()
        #expect(exit == CodexHandTransport.stoppedExit)
        #expect(transport.stopCalls == 1)
    }

    // MARK: Words for the log

    @Test func aFailureIsLoggedAsACodeOfOctopodsOwn() {
        #expect(CodexSession.code(of: .notRunning) == "not running")
        #expect(CodexSession.code(of: .launchFailed("spawn")) == "spawn")
        #expect(CodexSession.code(of: .handshakeFailed("thread id")) == "thread id")
        #expect(CodexSession.code(of: .refused("rpc error -32600")) == "rpc error -32600")
        #expect(CodexSession.code(of: .unsupported("fork at launch")) == "fork at launch")
        #expect(CodexSession.code(of: .timedOut("thread/start")) == "timed out: thread/start")
        #expect(CodexSession.code(of: .apiKeyInUse) == "api key in use")
        #expect(CodexSession.code(of: .versionUnsupported(found: "\u{1B}[31mx", supported: "0.172")) == "version unsupported")
        #expect(CodexSession.seconds(.milliseconds(1_500)) == 1.5)
    }
}

import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// C3: how a session ends, what a deadline does, and what hostile output cannot do.
@Suite(.timeLimit(.minutes(1)))
struct ClaudeSessionLifecycleTests {
    private typealias H = SessionHarness

    private let interruptReply = [
        #"{"expect":{"type":"control_request","request":{"subtype":"interrupt"}},"capture":{"i":"request_id"}}"#,
        #"{"send":{"type":"control_response","response":{"subtype":"success","request_id":"${i}","response":{"still_queued":[]}}}}"#,
        #"{"send":{"type":"result","subtype":"error_during_execution","is_error":true}}"#,
    ]

    /// A started session whose first turn is running.
    private func working(
        _ steps: [String], clock: SessionClock = SessionClock(), timeout: Duration = .seconds(30), log: SessionLog = SessionLog()
    ) async throws -> (ClaudeSession, ScriptedTransport) {
        let (session, transport) = H.make(H.script([H.expectUser, H.initLine()] + steps), clock: clock, timeout: timeout, log: log)
        try await session.start()
        _ = try await session.send(H.input("go"))
        _ = await H.events(session, until: H.isTurnStart)
        return (session, transport)
    }

    // MARK: Stop

    @Test func stoppingAnIdleSessionStopsTheProcessOnce() async throws {
        let (session, transport) = H.make(H.script())
        try await session.start()
        #expect(await session.stop() == ScriptedTransport.requestedExit)
        #expect(await session.stop() == ScriptedTransport.requestedExit)
        #expect(transport.stopCalls == 1)
        #expect(transport.written.count == 1)
        #expect(await H.allEvents(session).last == .exited(ScriptedTransport.requestedExit))
        await #expect(throws: AgentFailure.notRunning) { try await session.send(H.input("hi")) }
        await #expect(throws: AgentFailure.notRunning) { try await session.interrupt() }
        await #expect(throws: AgentFailure.notRunning) { try await session.apply(.model("opus")) }
        await #expect(throws: AgentFailure.notRunning) { try await session.cancelInput(H.first) }
    }

    @Test func stoppingInterruptsARunningTurnAndWaitsForItsEnd() async throws {
        let (session, transport) = try await working(interruptReply)
        _ = await session.stop()
        #expect(transport.written.last?["request"]?["subtype"] == "interrupt")
        #expect(transport.stopCalls == 1)
        let events = await H.allEvents(session)
        // The turn ended by itself, before the process was stopped.
        #expect(events.filter(H.isTurnEnd) == [.turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false))])
        #expect(events.last == .exited(ScriptedTransport.requestedExit))
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func stoppingDoesNotWaitLongerThanItsBoundForATurnThatWillNotEnd() async throws {
        // The interrupt is answered, the turn never ends: five seconds of the clock, then stop.
        let clock = SessionClock()
        let (session, transport) = try await working(Array(interruptReply.dropLast()), clock: clock)
        let stopping = Task { await session.stop() }
        await H.eventually("the interrupt") { transport.written.count == 3 }
        try await Task.sleep(for: .milliseconds(30))
        #expect(transport.stopCalls == 0)
        clock.advance(by: 4.9)
        try await Task.sleep(for: .milliseconds(30))
        #expect(transport.stopCalls == 0)
        clock.advance(by: 0.2)
        #expect(await stopping.value == ScriptedTransport.requestedExit)
        #expect(transport.stopCalls == 1)
        #expect(await H.allEvents(session).suffix(2) == [
            .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .exited(ScriptedTransport.requestedExit),
        ])
    }

    @Test func stoppingAProcessThatIgnoresTheInterruptIsBoundedToo() async throws {
        let (session, transport) = try await working([H.expectAny], clock: SessionClock(step: 1))
        #expect(await session.stop() == ScriptedTransport.requestedExit)
        #expect(transport.stopCalls == 1)
    }

    @Test func stoppingIsNotHeldByAProcessThatReadsNothing() async throws {
        // The clock stands still and the interrupt's write never returns: real time bounds both.
        let transport = HandTransport()
        let session = try await H.started(transport)
        _ = try await session.send(H.input("go"))
        transport.send(H.handInit)
        _ = await H.events(session, until: H.isTurnStart)
        transport.block()
        #expect(await session.stop() == ScriptedTransport.requestedExit)
        #expect(transport.stopCalls == 1)
        #expect(await H.allEvents(session).suffix(2) == [
            .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)), .exited(ScriptedTransport.requestedExit),
        ])
    }

    @Test func stoppingReadsTheTurnsEndEvenWhenNobodyTakesEvents() async throws {
        // The queue is full and nobody reads it: stop must still see the interrupted turn end.
        let flood = Array(repeating: #"{"oversized":9}"#, count: ClaudeSession.maxQueuedEvents + 50)
        let script = H.script([H.expectUser, H.initLine()] + flood + interruptReply)
        let (session, transport) = H.make(script)
        try await session.start()
        _ = try await session.send(H.input("go"))
        await H.eventually("the session stops reading") { session.queue.waitingWriters == 1 }
        _ = await session.stop()
        #expect(transport.unmetExpectations.isEmpty)
        #expect(await H.allEvents(session).filter(H.isTurnEnd) == [.turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false))])
    }

    @Test func aWriteThatDoesNotReturnTimesOutAndTheMessageIsNotCountedAsSent() async throws {
        let transport = HandTransport()
        let log = SessionLog()
        let session = try await H.started(transport, log: log)
        transport.block()
        await #expect(throws: AgentFailure.timedOut("write")) { try await session.send(H.input("go")) }
        // It may still land: the id stays this session's, so what the process says of it is shown.
        #expect(await session.sent.contains(H.first))
        #expect(log.lines.contains("claude session s1: write timed out: user"))
        // The session is over: the user is told, and nothing more is written. Neither call
        // starts a write, so neither can wait for one to time out.
        let writes = transport.writeCalls
        await #expect(throws: AgentFailure.timedOut("write")) { try await session.apply(.model("opus")) }
        await #expect(throws: AgentFailure.timedOut("write")) { try await session.send(H.input("again", id: H.second)) }
        #expect(transport.writeCalls == writes)
        let events = await H.allEvents(session)
        #expect(H.warnings(events) == ["unresponsive"])
        #expect(events.last == .exited(ScriptedTransport.requestedExit))
        #expect(transport.stopCalls == 1)
        #expect(transport.stuckWrites == 0)
    }

    @Test func twoWritesThatTimeOutTogetherStopTheSessionOnce() async throws {
        let transport = HandTransport()
        let session = try await H.started(transport, writeTimeout: .seconds(2))
        transport.block()
        // Both writes are under way before either times out: the user is told once.
        let sending = Task { await H.failure { try await session.send(H.input("go")) } }
        let applying = Task { await H.failure { try await session.apply(.model("opus")) } }
        await H.eventually("both writes are stuck") { transport.stuckWrites == 2 }
        #expect(await [sending.value, applying.value] == [.timedOut("write"), .timedOut("write")])
        let events = await H.allEvents(session)
        #expect(H.warnings(events) == ["unresponsive"])
        #expect(transport.stopCalls == 1)
    }

    @Test func onlyTheAnswerToInitializeIsTheHandshake() async {
        let transport = HandTransport()
        let session = H.session(transport)
        let starting = Task { await H.failure { try await session.start() } }
        await H.eventually("initialize") { transport.written.count == 1 }
        // A reply under another id is nobody's, however good it looks.
        transport.send(#"{"type":"control_response","response":{"subtype":"success","request_id":"octopod_2","response":\#(H.reply)}}"#)
        transport.output.yield(.oversizedLine(bytes: 1))
        #expect(await H.firstEvent(session) == .notice(.oversizedLine(1)))
        #expect(await session.phase == .starting)
        _ = await session.stop()
        #expect(await starting.value == .handshakeFailed("not running"))
    }

    @Test func theLinesTheTransportLostAreReportedWithTheExit() async throws {
        let transport = HandTransport()
        let session = try await H.started(transport)
        let exit = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "\u{1B}[1mbye", lost: 3)
        transport.output.yield(.exited(exit))
        transport.output.finish()
        let cleaned = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "bye", lost: 3)
        // As after a restore: lines that are gone are said to be gone, before the end.
        #expect(await H.allEvents(session).suffix(2) == [.notice(.warning("history-incomplete")), .exited(cleaned)])
        #expect(await session.stop() == cleaned)
        #expect(await session.stop().lost == 3)
    }

    @Test func aSessionStoppedBeforeItStartedNeverStarts() async {
        let (session, transport) = H.make(H.script())
        #expect(await session.stop() == ScriptedTransport.requestedExit)
        #expect(transport.stopCalls == 1)
        #expect(await H.allEvents(session) == [.exited(ScriptedTransport.requestedExit)])
        await #expect(throws: AgentFailure.refused("already started")) { try await session.start() }
        #expect(transport.written.isEmpty)
    }

    @Test func stoppingDuringTheHandshakeFailsTheStart() async {
        let (session, transport) = H.make(H.lines([H.expectAny]))
        let starting = Task { await H.failure { try await session.start() } }
        await H.eventually("initialize") { transport.written.count == 1 }
        _ = await session.stop()
        #expect(await starting.value == .handshakeFailed("not running"))
        #expect(transport.stopCalls == 1)
    }

    @Test func aConsumerThatCancelsTakesTheProcessWithIt() async throws {
        let (session, transport) = H.make(H.script())
        try await session.start()
        let consumer = Task {
            for await _ in session.events {}
        }
        try await Task.sleep(for: .milliseconds(20))
        consumer.cancel()
        await H.eventually("the stop") { transport.stopCalls == 1 }
        await H.eventually("the end") { await H.failure { try await session.interrupt() } == .notRunning }
    }

    // MARK: Crashes

    @Test func aCrashFailsEveryWaiterAndEndsTheStream() async throws {
        let log = SessionLog()
        let (session, transport) = H.make("claude/crash", log: log)
        try await session.start()
        _ = try await session.send(H.input("go"))
        await #expect(throws: AgentFailure.notRunning) { try await session.apply(.model("sonnet")) }
        let events = await H.allEvents(session)
        // The stderr tail is cleaned before anyone sees it.
        #expect(events.last == .exited(AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "fatal: out of memory")))
        #expect(events.contains(.turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false))))
        await #expect(throws: AgentFailure.notRunning) { try await session.send(H.input("again", id: H.second)) }
        #expect(log.lines.last == "claude session s1: exited: crashed")
        #expect(!log.lines.joined().contains("memory"))
        // Stopping afterwards reports the crash, not a requested stop.
        #expect(await session.stop().reason == .crashed)
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func aStreamThatEndsWithoutAnExitIsACrash() async {
        let transport = HandTransport()
        let session = H.session(transport)
        let starting = Task { await H.failure { try await session.start() } }
        await H.eventually("initialize") { transport.written.count == 1 }
        transport.output.finish()
        #expect(await starting.value == .handshakeFailed("not running"))
        #expect(await H.allEvents(session) == [.exited(ClaudeSession.lostExit)])
    }

    // MARK: Deadlines

    @Test func aRequestTimesOutWithoutEndingTheSession() async throws {
        let clock = SessionClock()
        let log = SessionLog()
        let (session, transport) = H.make(H.script([H.expectAny, H.expectUser, H.initLine()]), clock: clock, timeout: .milliseconds(50), log: log)
        try await session.start()
        let waiting = Task { await H.failure { try await session.apply(.model("sonnet")) } }
        await H.eventually("the request") { transport.written.count == 2 }
        // The deadline is on the injected clock: real time passing changes nothing.
        try await Task.sleep(for: .milliseconds(120))
        #expect(await session.correlator.count == 1)
        clock.advance(by: 0.049)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await session.correlator.count == 1)
        clock.advance(by: 0.001)
        #expect(await waiting.value == .timedOut("set_model"))
        #expect(log.lines.contains("claude session s1: requests timed out: 1"))
        // The session goes on, and the watchdog went with the last request.
        #expect(try await session.send(H.input("still here")) == .startedTurn)
        #expect(await H.events(session, until: H.isTurnStart).last == .turnStarted(id: nil))
        await H.eventually("the watchdog ends") { await session.watchdog == nil }
        #expect(transport.stopCalls == 0)
    }

    @Test func aLateAnswerToATimedOutRequestIsNobodys() async throws {
        let late = #"{"send":{"type":"control_response","response":{"subtype":"success","request_id":"octopod_2","response":{}}}}"#
        let stray = #"{"send":{"type":"control_response","response":{"subtype":"success","request_id":"never-sent","response":{}}}}"#
        let log = SessionLog()
        let clock = SessionClock()
        let (session, transport) = H.make(H.script([H.expectAny, H.expectUser, late, stray, #"{"exit":0}"#]), clock: clock, log: log)
        try await session.start()
        let waiting = Task { await H.failure { try await session.apply(.model("sonnet")) } }
        await H.eventually("the request") { transport.written.count == 2 }
        clock.advance(by: 30)
        #expect(await waiting.value == .timedOut("set_model"))
        _ = try await session.send(H.input("go"))
        _ = await H.allEvents(session)
        #expect(log.lines.last == "claude session s1: exited: endOfStream lines: unexpected-response=2")
    }

    @Test func noMoreRequestsWaitThanTheBound() async throws {
        let clock = SessionClock()
        let cap = ControlCorrelator.maxPending
        let (session, transport) = H.make(H.script(Array(repeating: H.expectAny, count: cap)), clock: clock)
        try await session.start()
        let waiting = (0..<cap).map { _ in Task { await H.failure { try await session.apply(.effort("high")) } } }
        await H.eventually("every request") { transport.written.count == cap + 1 }
        await #expect(throws: AgentFailure.refused("too many requests")) { try await session.apply(.effort("high")) }
        #expect(transport.written.count == cap + 1)
        clock.advance(by: 31)
        for task in waiting {
            #expect(await task.value == .timedOut("apply_flag_settings"))
        }
    }

    @Test func aRequestThatCouldNotBeWrittenIsForgotten() async throws {
        let transport = RefusingTransport(H.script()) { $0["request"]?["subtype"] == "set_model" ? .notRunning : nil }
        let session = H.session(transport)
        try await session.start()
        await #expect(throws: AgentFailure.notRunning) { try await session.apply(.model("sonnet")) }
        #expect(await session.correlator.isEmpty)
    }

    // MARK: Hostile output

    @Test func outputNobodyReadsIsBoundedByTheConsumer() async throws {
        // 6 000 events and nobody listening: the session stops reading at its bound.
        let flood = Array(repeating: #"{"oversized":9}"#, count: 6_000)
        let (session, _) = H.make(H.script(flood + [#"{"exit":0}"#]))
        try await session.start()
        await H.eventually("the session stops reading") { session.queue.waitingWriters == 1 }
        #expect(session.queue.count == ClaudeSession.maxQueuedEvents)
        let events = await H.allEvents(session)
        // The first dropped line also says, once, that the history is incomplete.
        #expect(events.count == 6_004)
        #expect(events[2] == .notice(.oversizedLine(9)))
        #expect(events[3] == .notice(.warning("history-incomplete")))
        #expect(events[6_002] == .notice(.oversizedLine(9)))
        #expect(H.warnings(events) == ["history-incomplete"])
    }

    @Test func linesOctopodCannotReadAreCountedNotShown() async throws {
        let kinds = (0..<40).map { H.send(#"{"type":"kind_\#($0)"}"#) }
        let junk = [
            #"{"sendRaw":"not json at all"}"#, #"{"sendRaw":"\u001b[31m{\"type\":"}"#, #"{"sendRaw":"[1,2,3]"}"#,
            H.send(#"{"type":"tele‮metry"}"#), H.send(#"{"type":"system"}"#), H.send(#"{"type":"keep_alive"}"#),
            H.send(#"{"type":"keep_alive"}"#),
        ]
        let log = SessionLog()
        let (session, transport) = H.make(H.script([H.expectUser] + junk + kinds + [#"{"exit":0}"#]), log: log)
        try await session.start()
        _ = try await session.send(H.input("go"))
        let events = await H.allEvents(session)
        #expect(events.count == 3)
        let summary = try #require(log.lines.last)
        #expect(summary.contains("undecodable=3") && summary.contains("unknown:keep_alive=2") && summary.contains("unknown:invalid=1"))
        #expect(summary.contains("unknown:system=1") && summary.contains("unknown:kind_0=1") && summary.contains("other="))
        // The kinds counted by name are bounded, whatever the process invents.
        #expect(summary.split(separator: " ").count { $0.contains("=") } <= ClaudeSession.maxCountedKinds + 1)
        #expect(!summary.contains("\u{202E}") && !summary.contains("not json"))
        #expect(transport.stopCalls == 0)
    }
}

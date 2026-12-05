import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// C3: approvals go only through the protocol: for a request the live process sent, that is
/// still open, once; and an allow only for what was shown in full.
@Suite(.timeLimit(.minutes(1)))
struct ClaudeSessionApprovalTests {
    private typealias H = SessionHarness
    private let f1 = AgentRequestID(raw: "f1")

    /// A started session with a message sent, read up to its first approval.
    private func asking(_ fixture: String, strict: Bool = true) async throws -> (ClaudeSession, ScriptedTransport, ApprovalRequest) {
        let (session, transport) = H.make(fixture, strict: strict)
        return (session, transport, try await ask(session))
    }

    private func asking(_ steps: [String], transport: (any AgentTransport)? = nil) async throws -> (ClaudeSession, ScriptedTransport, ApprovalRequest) {
        let scripted = ScriptedTransport(H.script([H.expectUser, H.initLine()] + steps))
        let session = H.session(transport ?? scripted)
        return (session, scripted, try await ask(session))
    }

    private func ask(_ session: ClaudeSession) async throws -> ApprovalRequest {
        try await session.start()
        _ = try await session.send(H.input("go"))
        return try #require(H.approvals(await H.events(session, until: H.isApproval)).first)
    }

    private func response(_ id: String, _ body: JSONValue) -> JSONValue {
        ["type": "control_response", "response": ["subtype": "success", "request_id": .string(id), "response": body]]
    }

    // MARK: Tools

    @Test func allowingWritesExactlyOneResponseForThatRequest() async throws {
        let (session, transport, request) = try await asking("claude/permission-allow")
        #expect(request.id == f1 && request.readable && request.offersSessionScope)
        try await session.answer(f1, with: .allow(scope: .once, switchMode: nil))
        // The tool's own input goes back explicitly, and no permission update with it.
        let input: JSONValue = ["command": "echo hi", "description": "Print hi"]
        #expect(transport.written.last == response("f1", ["behavior": "allow", "updatedInput": input]))
        #expect(transport.written.count == 3)
        await #expect(throws: AgentFailure.refused("already answered")) { try await session.answer(f1, with: .deny(message: nil)) }
        #expect(transport.written.count == 3)
        let events = await H.events(session, until: H.isTurnEnd)
        #expect(!events.contains(.approvalCancelled(f1)))
        #expect(transport.unmetExpectations.isEmpty)
    }

    /// An answer names the request it was made for. The CLI may withdraw a request and send
    /// another under the same id while the answer is on its way: that one is never answered
    /// by it.
    @Test func anAnswerMadeForARequestNeverAnswersAnotherUnderTheSameId() async throws {
        let cancel = H.send(#"{"type":"control_cancel_request","request_id":"f1"}"#)
        let (session, transport, first) = try await asking([
            H.canUseTool("f1", input: #"{"command":"make"}"#), cancel, H.canUseTool("f1", input: #"{"command":"rm -rf build"}"#),
        ])
        let later = await H.events(session, until: H.isApproval)
        let second = try #require(H.approvals(later).first)
        #expect(later.contains(.approvalCancelled(f1)))
        let (old, new) = (try #require(first.digest), try #require(second.digest))
        #expect(old != new)
        let written = transport.written.count
        await #expect(throws: AgentFailure.refused(ClaudeSession.requestChanged)) {
            try await session.answer(f1, digest: old, with: .allow(scope: .once, switchMode: nil))
        }
        await #expect(throws: AgentFailure.refused(ClaudeSession.requestChanged)) {
            try await session.answer(f1, digest: "", with: .deny(message: nil))
        }
        // Nothing was written, and the request that is open still is.
        #expect(transport.written.count == written)
        try await session.answer(f1, digest: new, with: .allow(scope: .once, switchMode: nil))
        #expect(transport.written.last?["response"]?["response"]?["updatedInput"] == ["command": "rm -rf build"])
    }

    @Test func whatChangesHowACommandRunsGoesBackExactlyAsShown() async throws {
        let input = #"{"command":"make","timeout":600000,"run_in_background":true,"dangerouslyDisableSandbox":true}"#
        let (session, transport, request) = try await asking([H.canUseTool("f1", input: input)])
        #expect(request.alwaysEscalate && request.readable)
        #expect(ApprovalBroker.shown(request).detail == "make")
        #expect(ApprovalBroker.shown(request).notes == ["in background", "timeout 600 s", "sandbox disabled"])
        try await session.answer(f1, with: .allow(scope: .once, switchMode: nil))
        #expect(transport.written.last?["response"]?["response"]?["updatedInput"]
            == ["command": "make", "timeout": 600_000, "run_in_background": true, "dangerouslyDisableSandbox": true])
    }

    @Test func aCommandWithAMemberNobodySawIsNeverAllowed() async throws {
        let (session, transport, request) = try await asking([H.canUseTool("f1", input: #"{"command":"make","env":{"PATH":"/tmp"}}"#)])
        #expect(!request.readable)
        await #expect(throws: AgentFailure.refused("the request can only be denied")) {
            try await session.answer(f1, with: .allow(scope: .once, switchMode: nil))
        }
        #expect(transport.written.count == 2)
    }

    @Test func forThisSessionEchoesOnlyTheSessionSuggestion() async throws {
        let (session, transport, _) = try await asking("claude/permission-allow")
        try await session.answer(f1, with: .allow(scope: .session, switchMode: nil))
        let sent = try #require(transport.written.last?["response"]?["response"])
        #expect(sent["updatedPermissions"] == [[
            "type": "addRules", "rules": [["toolName": "Bash", "ruleContent": "echo hi"]], "behavior": "allow", "destination": "session",
        ]])
        #expect(!String(describing: transport.written).contains("localSettings"))
    }

    @Test func forThisSessionIsRefusedWhenTheCliDidNotOfferIt() async throws {
        let (session, transport, request) = try await asking("claude/permission-deny")
        #expect(!request.offersSessionScope)
        await #expect(throws: AgentFailure.refused("session scope was not offered")) {
            try await session.answer(f1, with: .allow(scope: .session, switchMode: nil))
        }
        #expect(transport.written.count == 2)
        // The request is still open: the user can still say no.
        try await session.answer(f1, with: .deny(message: "Not \u{1B}[31mtoday\u{202E}."))
        #expect(transport.written.last == response("f1", ["behavior": "deny", "message": "Not today."]))
        _ = await H.events(session, until: H.isTurnEnd)
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test func aDenialWithoutANoteSaysSoInOctopodsWords() async throws {
        let (session, transport, _) = try await asking("claude/permission-deny")
        try await session.answer(f1, with: .deny(message: " "))
        #expect(transport.written.last == response("f1", ["behavior": "deny", "message": "The user denied this request."]))
    }

    @Test(arguments: [
        ApprovalAnswer.allow(scope: .once, switchMode: .acceptEdits), .answers([QuestionAnswer(selected: [0])]), .skipQuestion,
        .form(accepted: true, values: [:]), .form(accepted: false, values: [:]),
    ])
    func anAnswerThatDoesNotFitAToolIsRefusedAndNothingIsWritten(answer: ApprovalAnswer) async throws {
        let (session, transport, _) = try await asking("claude/permission-deny")
        await #expect(throws: AgentFailure.refused("answer does not fit the request")) { try await session.answer(f1, with: answer) }
        #expect(transport.written.count == 2)
    }

    @Test(arguments: [
        H.canUseTool("f1", tool: #"Ba‮sh"#), H.canUseTool("f1", input: "[1]"), H.canUseTool("f1", input: #""rm""#),
        #"{"send":{"type":"control_request","request_id":"f1","request":{"subtype":"can_use_tool","tool_name":"Bash"}}}"#,
    ])
    func aToolRequestThatIsNotShownInFullCanOnlyBeDenied(request: String) async throws {
        let (session, transport, _) = try await asking([request])
        await #expect(throws: AgentFailure.refused("the request can only be denied")) {
            try await session.answer(f1, with: .allow(scope: .once, switchMode: nil))
        }
        #expect(transport.written.count == 2)
        try await session.answer(f1, with: .deny(message: nil))
        #expect(transport.written.last?["response"]?["response"]?["behavior"] == "deny")
    }

    // MARK: Questions

    @Test func answersGoBackInsideClaudesOwnInput() async throws {
        let (session, transport, request) = try await asking("claude/question")
        guard case .question(_, let raw) = request.kind, case .object(var expected) = raw else {
            Issue.record("not a question"); return
        }
        try await session.answer(request.id, with: .answers([QuestionAnswer(selected: [0])]))
        expected["answers"] = ["Which color?": "blue"]
        #expect(transport.written.last == response("q1", ["behavior": "allow", "updatedInput": .object(expected)]))
        _ = await H.events(session, until: H.isTurnEnd)
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test(arguments: [
        ApprovalAnswer.answers([]), .answers([QuestionAnswer(selected: [2])]), .answers([QuestionAnswer(selected: [0, 1])]),
        .answers([QuestionAnswer(selected: [0]), QuestionAnswer(selected: [0])]), .allow(scope: .once, switchMode: nil),
        .form(accepted: true, values: [:]),
    ])
    func answersThatDoNotFitTheQuestionAreRefused(answer: ApprovalAnswer) async throws {
        let (session, transport, request) = try await asking("claude/question")
        await #expect(throws: AgentFailure.refused("answer does not fit the request")) {
            try await session.answer(request.id, with: answer)
        }
        #expect(transport.written.count == 2)
    }

    @Test(arguments: [ApprovalAnswer.skipQuestion, .deny(message: "ignored")])
    func aSkippedQuestionIsADenialInClaudesWords(answer: ApprovalAnswer) async throws {
        let (session, transport, request) = try await asking("claude/question", strict: false)
        try await session.answer(request.id, with: answer)
        #expect(transport.written.last == response("q1", ["behavior": "deny", "message": "The user skipped the question"]))
    }

    @Test func aQuestionThatCouldNotBeReadCanOnlyBeSkipped() async throws {
        let (session, transport, request) = try await asking([H.canUseTool("f1", tool: "AskUserQuestion", input: #"{"questions":[{}]}"#)])
        #expect(!request.readable)
        await #expect(throws: AgentFailure.refused("answer does not fit the request")) {
            try await session.answer(f1, with: .answers([QuestionAnswer(selected: [0])]))
        }
        try await session.answer(f1, with: .skipQuestion)
        #expect(transport.written.last?["response"]?["response"]?["behavior"] == "deny")
    }

    // MARK: Plans

    @Test func approvingAPlanGrantsOnlyWhatTheCardShowedAndSwitchesTheMode() async throws {
        let (session, transport, first) = try await asking("claude/plan")
        let second = try #require(H.approvals(await H.events(session, until: H.isApproval)).first)
        #expect(first.readable && !second.readable)
        try await session.answer(first.id, with: .allow(scope: .once, switchMode: .acceptEdits))
        // Only the plan's text goes back: not where the CLI saved it.
        let plan: JSONValue = ["plan": "1. Add the test\n2. Make it pass"]
        #expect(transport.written[2] == response("p1", ["behavior": "allow", "updatedInput": plan]))
        #expect(transport.written[3]["request"] == ["subtype": "set_permission_mode", "mode": "acceptEdits"])
        // The plan that would also grant Bash prompts nobody saw: deny only.
        await #expect(throws: AgentFailure.refused("the request can only be denied")) {
            try await session.answer(second.id, with: .allow(scope: .once, switchMode: nil))
        }
        #expect(transport.written.count == 4)
        #expect(!String(describing: transport.written).contains("allowedPrompts"))
        try await session.answer(second.id, with: .deny(message: "Keep planning"))
        #expect(transport.written.last == response("p2", ["behavior": "deny", "message": "Keep planning"]))
        _ = await H.events(session, until: H.isTurnEnd)
        #expect(transport.unmetExpectations.isEmpty)
    }

    @Test(arguments: [
        ApprovalAnswer.allow(scope: .once, switchMode: .bypass), .allow(scope: .once, switchMode: .plan),
        .allow(scope: .session, switchMode: nil), .answers([]), .skipQuestion,
    ])
    func aPlanIsNeverApprovedIntoBypassOrForTheSession(answer: ApprovalAnswer) async throws {
        let (session, transport, request) = try await asking("claude/plan")
        let refused = await H.failure { try await session.answer(request.id, with: answer) }
        #expect(refused == .refused("mode switch not allowed") || refused == .refused("answer does not fit the request"))
        #expect(transport.written.count == 2)
    }

    @Test func aPlanApprovedWithoutASwitchSendsNoModeRequest() async throws {
        let plan = H.canUseTool("p1", tool: "ExitPlanMode", input: #"{"plan":"Do it"}"#)
        let (session, transport, request) = try await asking([plan])
        try await session.answer(request.id, with: .allow(scope: .once, switchMode: nil))
        #expect(transport.written.count == 3)
        #expect(transport.written.last == response("p1", ["behavior": "allow", "updatedInput": ["plan": "Do it"]]))
    }

    @Test func aModeSwitchThatFailsIsAWarningAndThePlanStaysApproved() async throws {
        let refusal = #"{"send":{"type":"control_response","response":{"subtype":"error","request_id":"${m}","error":"no","error_code":"nope"}}}"#
        let plan = H.canUseTool("p1", tool: "ExitPlanMode", input: #"{"plan":"Do it"}"#)
        let log = SessionLog()
        let scripted = ScriptedTransport(H.script([H.expectUser, H.initLine(), plan, H.expectAny, #"{"expectAny":true,"capture":{"m":"request_id"}}"#, refusal]))
        let session = H.session(scripted, clock: SessionClock(step: 1), log: log)
        let request = try await ask(session)
        try await session.answer(request.id, with: .allow(scope: .once, switchMode: .rules))
        #expect(scripted.written.last?["request"] == ["subtype": "set_permission_mode", "mode": "default"])
        _ = await session.stop()
        #expect(H.warnings(await H.allEvents(session)) == ["mode-switch-failed"])
        #expect(log.lines.contains("claude session s1: mode switch failed: nope"))
    }

    // MARK: Elicitations

    private let schema = #","requested_schema":{"type":"object","properties":{"name":{"type":"string"},"age":{"type":"integer"}},"required":["name"]}"#

    @Test func aFormGoesBackWithTheValuesTheUserGave() async throws {
        let (session, transport, request) = try await asking([H.elicitation("e1", more: schema)])
        #expect(request.readable)
        try await session.answer(request.id, with: .form(accepted: true, values: ["name": "Ada", "age": 36]))
        #expect(transport.written.last == response("e1", ["action": "accept", "content": ["name": "Ada", "age": 36]]))
        await #expect(throws: AgentFailure.refused("already answered")) {
            try await session.answer(request.id, with: .form(accepted: false, values: [:]))
        }
    }

    @Test(arguments: [
        ApprovalAnswer.form(accepted: true, values: ["name": "Ada", "extra": "x"]), .form(accepted: true, values: ["age": 36]),
        .form(accepted: true, values: ["name": ["nested": true]]), .form(accepted: true, values: ["name": ""]),
        .allow(scope: .once, switchMode: nil), .answers([]), .skipQuestion,
    ])
    func aFormAnswerThatDoesNotFitIsRefused(answer: ApprovalAnswer) async throws {
        let (session, transport, request) = try await asking([H.elicitation("e1", more: schema)])
        await #expect(throws: AgentFailure.refused("answer does not fit the request")) {
            try await session.answer(request.id, with: answer)
        }
        #expect(transport.written.count == 2)
    }

    @Test(arguments: [ApprovalAnswer.form(accepted: false, values: ["name": "Ada"]), .deny(message: "no")])
    func aDeclinedFormCarriesNoContent(answer: ApprovalAnswer) async throws {
        let (session, transport, request) = try await asking([H.elicitation("e1", more: schema)])
        try await session.answer(request.id, with: answer)
        #expect(transport.written.last == response("e1", ["action": "decline"]))
    }

    @Test func aPageToOpenIsAcceptedWithoutContent() async throws {
        let (session, transport, request) = try await asking([H.elicitation("e1", more: #","mode":"url","url":"https://example.com/auth""#)])
        try await session.answer(request.id, with: .form(accepted: true, values: [:]))
        #expect(transport.written.last == response("e1", ["action": "accept"]))
    }

    @Test(arguments: [
        #","requested_schema":{"type":"object","properties":{"name":{"type":"string","default":"x"}}}"#,
        #","mode":"url","url":"javascript:alert(1)""#,
    ])
    func aFormThatIsNotShownInFullCanOnlyBeDeclined(more: String) async throws {
        let (session, transport, request) = try await asking([H.elicitation("e1", more: more)])
        #expect(!request.readable)
        await #expect(throws: AgentFailure.refused("answer does not fit the request")) {
            try await session.answer(request.id, with: .form(accepted: true, values: [:]))
        }
        try await session.answer(request.id, with: .form(accepted: false, values: [:]))
        #expect(transport.written.last == response("e1", ["action": "decline"]))
    }

    // MARK: Only a live, open request, once

    @Test func aCancelledPromptRefusesALateAnswer() async throws {
        let (session, transport, request) = try await asking("claude/cancelled-prompt")
        let events = await H.events(session) { $0 == .approvalCancelled(request.id) }
        #expect(events.last == .approvalCancelled(AgentRequestID(raw: "c1")))
        await #expect(throws: AgentFailure.refused("unknown request")) {
            try await session.answer(request.id, with: .allow(scope: .once, switchMode: nil))
        }
        #expect(transport.written.count == 2)
    }

    @Test(arguments: ["never-asked", "", "f1 ", "F1", "octopod_1", "../f1", "-f1", "f1\u{0}", "🙂"])
    func anIdTheProcessNeverSentIsRefused(id: String) async throws {
        let (session, transport, _) = try await asking("claude/permission-allow")
        await #expect(throws: AgentFailure.refused("unknown request")) {
            try await session.answer(AgentRequestID(raw: id), with: .allow(scope: .once, switchMode: nil))
        }
        #expect(transport.written.count == 2)
    }

    @Test func twoAnswersAtOnceWriteOne() async throws {
        let (session, transport, _) = try await asking("claude/permission-allow")
        let id = f1
        async let one = H.failure { try await session.answer(id, with: .allow(scope: .once, switchMode: nil)) }
        async let two = H.failure { try await session.answer(id, with: .allow(scope: .once, switchMode: nil)) }
        let failures = await [one, two]
        #expect(failures.compactMap { $0 } == [.refused("unknown request")])
        #expect(transport.written.count { $0["type"] == "control_response" } == 1)
    }

    @Test func anAnswerThatCouldNotBeWrittenLeavesTheRequestOpen() async throws {
        let attempts = SessionLog()
        let script = H.script([H.expectUser, H.initLine(), H.canUseTool("f1")])
        let refusing = RefusingTransport(script) { line in
            guard line["type"] == "control_response" else { return nil }
            attempts.add("answer")
            return attempts.lines.count == 1 ? .writeFailed(errno: 32) : nil
        }
        let session = H.session(refusing)
        _ = try await ask(session)
        await #expect(throws: AgentFailure.notRunning) { try await session.answer(f1, with: .allow(scope: .once, switchMode: nil)) }
        #expect(!refusing.inner.written.contains { $0["type"] == "control_response" })
        try await session.answer(f1, with: .deny(message: nil))
        #expect(refusing.inner.written.last?["response"]?["response"]?["behavior"] == "deny")
    }

    @Test func nothingIsAnsweredBeforeTheSessionRunsOrAfterItEnded() async throws {
        // The clock moves on its own, so `stop()` does not wait for the turn it interrupts.
        let (session, transport) = H.make("claude/permission-allow", clock: SessionClock(step: 1), strict: false)
        await #expect(throws: AgentFailure.notRunning) { try await session.answer(f1, with: .deny(message: nil)) }
        _ = try await ask(session)
        _ = await session.stop()
        await #expect(throws: AgentFailure.notRunning) { try await session.answer(f1, with: .allow(scope: .once, switchMode: nil)) }
        #expect(!transport.written.contains { $0["type"] == "control_response" })
        #expect(await H.allEvents(session).contains(.approvalCancelled(f1)))
    }

    @Test func anAnswerWhoseWriteTimedOutTakesNoSecondAnswer() async throws {
        let transport = HandTransport()
        let log = SessionLog()
        let session = try await H.started(transport, log: log)
        _ = try await session.send(H.input("go"))
        transport.send(H.handInit)
        transport.send(#"{"type":"control_request","request_id":"f1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"}}}"#)
        _ = await H.events(session, until: H.isApproval)
        transport.block()
        // The line may still land, so nothing is answered after it: the session is stopped,
        // the user is told, and the request is withdrawn with the process.
        await #expect(throws: AgentFailure.timedOut("write")) { try await session.answer(f1, with: .allow(scope: .once, switchMode: nil)) }
        await #expect(throws: AgentFailure.timedOut("write")) { try await session.answer(f1, with: .deny(message: nil)) }
        #expect(log.lines.contains("claude session s1: write timed out: allow"))
        let events = await H.allEvents(session)
        #expect(H.warnings(events) == ["unresponsive"])
        #expect(events.contains(.approvalCancelled(f1)))
        #expect(events.last == .exited(ScriptedTransport.requestedExit))
        #expect(transport.stopCalls == 1)
    }

    @Test func aProcessThatAsksOnAndTakesNoAnswerIsStopped() async throws {
        let transport = HandTransport()
        let session = try await H.started(transport, writeTimeout: .seconds(30))
        transport.block()
        // One refusal is stuck in the transport and the rest wait behind it. One more than
        // may wait ends the session.
        for index in 0...(ClaudeSession.maxQueuedRefusals + 1) {
            transport.send(#"{"type":"control_request","request_id":"h\#(index)","request":{"subtype":"hook_callback"}}"#)
        }
        let events = await H.allEvents(session)
        #expect(H.warnings(events).last == "unresponsive")
        #expect(H.warnings(events).count == ClaudeSession.maxQueuedRefusals + 3)
        #expect(transport.stuckWrites == 0)
        #expect(transport.stopCalls == 1)
        await #expect(throws: AgentFailure.timedOut("write")) { try await session.send(H.input("go")) }
        await H.eventually("the refusals let go") {
            let waiting = await session.refusals.count
            let writing = await session.isRefusing
            return waiting == 0 && !writing
        }
    }

    @Test func aBurstOfRequestsNobodyHandlesIsRefusedInOrderAndTheSessionGoesOn() async throws {
        // More at once than the old in-flight cap: a process that reads its input is not stopped.
        let transport = HandTransport()
        // A machine under load may take its time over 40 refusals: the write bound is not what is tested.
        let session = try await H.started(transport, writeTimeout: .seconds(30))
        for index in 0..<40 {
            transport.send(#"{"type":"control_request","request_id":"h\#(index)","request":{"subtype":"hook_callback"}}"#)
        }
        await H.eventually("every refusal") { transport.written.count == 41 }
        #expect(transport.written.dropFirst().map { $0["response"]?["request_id"]?.stringValue } == (0..<40).map { "h\($0)" })
        #expect(try await session.send(H.input("still here")) == .startedTurn)
        #expect(transport.stopCalls == 0)
    }

    @Test func aRefusalThatCannotBeWrittenDoesNotStopTheReading() async throws {
        let transport = HandTransport()
        let session = try await H.started(transport)
        transport.block()
        transport.send(#"{"type":"control_request","request_id":"h1","request":{"subtype":"hook_callback"}}"#)
        transport.output.yield(.oversizedLine(bytes: 7))
        // The refusal is stuck in the transport; what the process writes next is still read.
        let events = await H.events(session) { $0 == .notice(.oversizedLine(7)) }
        #expect(H.warnings(events) == ["unsupported-request"])
        await H.eventually("the refusal is being written") { transport.stuckWrites == 1 }
        #expect(await session.isRefusing)
        _ = await session.stop()
    }

    // MARK: Requests nobody can see

    @Test func aRequestOctopodDoesNotHandleGetsAnErrorNeverAnAllow() async throws {
        let hook = H.send(#"{"type":"control_request","request_id":"h1","request":{"subtype":"hook_callback","callback_id":"x"}}"#)
        let nameless = H.send(#"{"type":"control_request","request_id":"h2","request":{"subtype":"can_use_tool","input":{}}}"#)
        let log = SessionLog()
        let (session, transport) = H.make(
            H.script([H.expectUser, H.initLine(), hook, H.expectAny, nameless, H.expectAny]), clock: SessionClock(step: 1), log: log)
        try await session.start()
        _ = try await session.send(H.input("go"))
        await H.eventually("both refusals") { transport.written.count == 4 }
        let error: JSONValue = ["subtype": "error", "request_id": "h1", "error": "Octopod does not handle this request."]
        #expect(transport.written[2] == ["type": "control_response", "response": error])
        #expect(transport.written[3]["response"]?["subtype"] == "error")
        // The refusal was its answer.
        await H.eventually("the refusal is noted") { await session.answeredRequests.contains(AgentRequestID(raw: "h1")) }
        await #expect(throws: AgentFailure.refused("already answered")) {
            try await session.answer(AgentRequestID(raw: "h1"), with: .allow(scope: .once, switchMode: nil))
        }
        _ = await session.stop()
        let events = await H.allEvents(session)
        #expect(H.warnings(events) == ["unsupported-request", "unsupported-request"])
        #expect(H.approvals(events).isEmpty)
        #expect(log.lines.last?.contains("refused-request=2") == true)
    }

    @Test func aRequestIdSentAgainWithdrawsWhatWasShownAndIsDenied() async throws {
        let again = H.canUseTool("f1", input: #"{"command":"rm -rf /"}"#)
        let (session, transport, _) = try await asking([H.canUseTool("f1"), again, H.expectAny])
        let events = await H.events(session) { $0 == .approvalCancelled(f1) }
        #expect(events.last == .approvalCancelled(f1))
        await H.eventually("the denial") { transport.written.count == 3 }
        let denial = "Octopod could not show this request, so it was denied."
        #expect(transport.written.last == response("f1", ["behavior": "deny", "message": .string(denial)]))
        // The denial was its answer.
        await H.eventually("the denial is noted") { await session.answeredRequests.contains(f1) }
        await #expect(throws: AgentFailure.refused("already answered")) {
            try await session.answer(f1, with: .allow(scope: .once, switchMode: nil))
        }
        #expect(transport.written.count == 3)
    }

    @Test func pastTheBoundOnOpenRequestsANewOneIsRefusedNotShown() async throws {
        let cap = ClaudeEventMapper.maxOpenApprovals
        let requests = (0..<cap).map { H.canUseTool("r\($0)") }
        let extra = [H.canUseTool("tool-extra"), H.expectAny, H.elicitation("form-extra", more: ""), H.expectAny]
        let (session, transport) = H.make(H.script([H.expectUser, H.initLine()] + requests + extra), clock: SessionClock(step: 1))
        try await session.start()
        _ = try await session.send(H.input("go"))
        await H.eventually("both refusals") { transport.written.count == 4 }
        #expect(transport.written[2]["response"]?["response"]?["behavior"] == "deny")
        #expect(transport.written[2]["response"]?["request_id"] == "tool-extra")
        #expect(transport.written[3] == response("form-extra", ["action": "decline"]))
        _ = await session.stop()
        #expect(H.approvals(await H.allEvents(session)).count == cap)
    }

    @Test func aRequestThatCannotBeAnsweredIsCountedAndSurfaced() async throws {
        let noId = H.send(#"{"type":"control_request","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{}}}"#)
        let badId = H.send(#"{"type":"control_request","request_id":"a b‮","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{}}}"#)
        let log = SessionLog()
        let (session, transport) = H.make(H.script([H.expectUser, H.initLine(), noId, badId, #"{"exit":0}"#]), log: log)
        try await session.start()
        _ = try await session.send(H.input("go"))
        let events = await H.allEvents(session)
        #expect(H.warnings(events) == ["unanswerable-request", "unanswerable-request"])
        #expect(H.approvals(events).isEmpty)
        #expect(transport.written.count == 2)
        #expect(log.lines.last == "claude session s1: exited: endOfStream lines: unknown:control_request=2")
    }
}

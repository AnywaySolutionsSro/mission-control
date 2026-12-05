import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// Answers to app-server's requests: only through the protocol, only for a request that is
/// open, once, and never an allow that was not given.
@Suite(.timeLimit(.minutes(2))) struct CodexSessionApprovalTests {
    typealias H = CodexHarness

    private static func id(_ raw: String) -> AgentRequestID { AgentRequestID(raw: raw) }
    private static let once = ApprovalAnswer.allow(scope: .once, switchMode: nil)
    private static let forSession = ApprovalAnswer.allow(scope: .session, switchMode: nil)
    private static let deny = ApprovalAnswer.deny(message: nil)

    /// A started session in a turn, with `asks` already sent by app-server.
    private func asked(_ asks: [AgentScript.Step], folderTrusted: Bool = true, writeTimeout: Duration = .seconds(10)) async throws
        -> CodexHarness {
        let harness = try await H.started([], then: CodexStep.turnStarts() + asks, folderTrusted: folderTrusted, writeTimeout: writeTimeout)
        _ = try await harness.session.send(codexInput("go"))
        return harness
    }

    private func refused(_ harness: CodexHarness, _ id: String, _ answer: ApprovalAnswer, _ reason: String) async {
        let before = harness.written.count
        await #expect(throws: AgentFailure.refused(reason), "\(answer)") { try await harness.session.answer(Self.id(id), with: answer) }
        #expect(harness.written.count == before, "\(answer)")
    }

    // MARK: Commands

    @Test func acceptForSessionOnlyWhenAsked() async throws {
        let harness = try await H.started(["codex/approval-accept"])
        _ = try await harness.session.send(codexInput("touch it"))
        let request = try await harness.approval()
        #expect(request.id == Self.id("0")); #expect(request.offersSessionScope); #expect(request.readable)
        // What the session adds is said in words the card shows.
        #expect(request.sessionRule == CodexEventMapper.sessionRule)
        #expect(ApprovalBroker.sessionNote(request) == "for the session: this exact command, without asking again")
        try await harness.session.answer(request.id, with: Self.forSession)
        #expect(harness.lastAsked == ["id": 0, "result": ["decision": "acceptForSession"]])
        await harness.events.wait { $0.contains { if case .turnEnded = $0 { true } else { false } } }
        // Codex closing a request Octopod answered withdraws nothing.
        #expect(!harness.events.all.contains(.approvalCancelled(request.id)))
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
        // The session is not offered: asking for it is refused, the request stays open, and a plain allow still works.
        let plain = try await asked([CodexStep.command(0)])
        _ = try await plain.approval()
        await refused(plain, "0", Self.forSession, "session scope was not offered")
        try await plain.session.answer(Self.id("0"), with: Self.once)
        #expect(plain.lastAsked == ["id": 0, "result": ["decision": "accept"]])
        // A list that offers nothing about the session, or no list at all, is not an offer either.
        let silent = try await asked([CodexStep.command(0, decisions: nil)])
        let unoffered = try await silent.approval()
        #expect(unoffered.offersSessionScope == false && unoffered.sessionRule == nil)
        await refused(silent, "0", Self.forSession, "session scope was not offered")
        try await silent.session.answer(Self.id("0"), with: Self.once)
        #expect(silent.lastAsked == ["id": 0, "result": ["decision": "accept"]])
    }

    /// Each request that is shown carries a digest of its own, and an answer made for one is
    /// refused for any other, whatever id it is open under.
    @Test func anAnswerNamesTheRequestItWasMadeFor() async throws {
        let harness = try await asked([CodexStep.command(0), CodexStep.command(1)])
        let (first, second) = (try await harness.approval(0), try await harness.approval(1))
        let (one, two) = (try #require(first.digest), try #require(second.digest))
        #expect(one != two)
        #expect(first.sessionRule == nil || first.offersSessionScope)
        let before = harness.written.count
        await #expect(throws: AgentFailure.refused(CodexSession.requestChanged)) {
            try await harness.session.answer(first.id, digest: two, with: Self.once)
        }
        #expect(harness.written.count == before)
        try await harness.session.answer(first.id, digest: one, with: Self.once)
        #expect(harness.written.last == ["id": 0, "result": ["decision": "accept"]])
        try await harness.session.answer(second.id, with: Self.deny)
        #expect(harness.written.last == ["id": 1, "result": ["decision": "decline"]])
    }

    @Test func denyDeclinesAndKeepsTheTurn() async throws {
        let harness = try await H.started(["codex/approval-decline"])
        _ = try await harness.session.send(codexInput("touch and remove"))
        try await harness.session.answer(try await harness.approval(0).id, with: Self.once)
        #expect(harness.lastAsked == ["id": 0, "result": ["decision": "accept"]])
        try await harness.session.answer(try await harness.approval(1).id, with: .deny(message: "not that one"))
        #expect(harness.lastAsked == ["id": 1, "result": ["decision": "decline"]])
        await harness.events.wait { $0.contains { if case .turnEnded = $0 { true } else { false } } }
        #expect(harness.events.turnEnds == [TurnEnd(outcome: .completed, startedByAgent: false)])
        #expect(!harness.methods.contains("turn/interrupt"))
        #expect(!harness.written.contains { $0["result"]?["decision"] == "cancel" })
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
    }

    @Test func anAnswerIsGivenOnceAndOnlyToARequestThatIsOpen() async throws {
        let harness = try await asked([CodexStep.command(0), CodexStep.command(1, item: "exec-2")])
        _ = try await harness.approval(1)
        for unknown in ["2", "", "-1", "00", "s:0", "0 ", "0\u{202E}", String(repeating: "9", count: 300), "🙂"] {
            for answer in [Self.once, Self.forSession, Self.deny] { await refused(harness, unknown, answer, "unknown request") }
        }
        try await harness.session.answer(Self.id("0"), with: Self.once)
        await refused(harness, "0", Self.once, "already answered")
        await refused(harness, "0", Self.deny, "already answered")
        #expect(harness.written.filter { $0["id"] == 0 && $0["result"] != nil }.count == 1)
        // The other one is still open.
        try await harness.session.answer(Self.id("1"), with: Self.deny)
        #expect(harness.lastAsked == ["id": 1, "result": ["decision": "decline"]])
    }

    @Test func aRequestCodexWithdrewCannotBeAnswered() async throws {
        let resolved = CodexStep.note("serverRequest/resolved", ["threadId": .string(H.thread), "requestId": 0])
        let harness = try await asked([CodexStep.command(0), resolved])
        await harness.events.wait { $0.contains(.approvalCancelled(Self.id("0"))) }
        await refused(harness, "0", Self.once, "unknown request")
        // The end of the turn withdraws what is open, too.
        let ended = try await asked([CodexStep.command(0), CodexStep.turnEnds()])
        await ended.events.wait { $0.contains(.approvalCancelled(Self.id("0"))) }
        await refused(ended, "0", Self.once, "unknown request")
    }

    @Test func aRequestThatCanOnlyBeDeniedIsNeverAllowed() async throws {
        // Codex does not offer `accept`.
        let harness = try await asked([CodexStep.command(0, decisions: ["decline", "cancel"])])
        #expect(try await harness.approval().readable == false)
        await refused(harness, "0", Self.once, "the request can only be denied")
        await refused(harness, "0", Self.forSession, "the request can only be denied")
        try await harness.session.answer(Self.id("0"), with: Self.deny)
        #expect(harness.lastAsked == ["id": 0, "result": ["decision": "decline"]])
    }

    @Test func anAnswerOfAnotherKindDoesNotFit() async throws {
        let harness = try await asked([CodexStep.command(0)])
        _ = try await harness.approval()
        let misfits: [ApprovalAnswer] = [
            .allow(scope: .once, switchMode: .acceptEdits), .allow(scope: .session, switchMode: .bypass), .skipQuestion,
            .answers([QuestionAnswer(selected: [0])]), .form(accepted: true, values: [:]), .form(accepted: false, values: [:]),
        ]
        for answer in misfits { await refused(harness, "0", answer, "answer does not fit the request") }
        try await harness.session.answer(Self.id("0"), with: Self.once)
        #expect(harness.lastAsked == ["id": 0, "result": ["decision": "accept"]])
    }

    @Test func aRequestWithATextIdIsAnsweredUnderThatId() async throws {
        let harness = try await asked([CodexStep.command("req-7")])
        #expect(try await harness.approval().id == Self.id("s:req-7"))
        try await harness.session.answer(Self.id("s:req-7"), with: Self.once)
        #expect(harness.lastAsked == ["id": "req-7", "result": ["decision": "accept"]])
    }

    @Test func noAnswerCanCarryAnAmendment() async throws {
        let harness = try await H.started(["codex/approval-accept"])
        _ = try await harness.session.send(codexInput("touch it"))
        try await harness.session.answer(try await harness.approval().id, with: Self.forSession)
        let all = harness.written.map { ScriptMatcher.text($0) }.joined()
        #expect(!all.contains("Amendment")); #expect(!all.contains("execpolicy"))
    }

    // MARK: Patches and permissions

    @Test func aPatchIsAcceptedOnceAndNeverForTheSession() async throws {
        let harness = try await H.started(["codex/untrusted"], folderTrusted: false)
        _ = try await harness.session.send(codexInput("edit a file"))
        let request = try await harness.approval()
        #expect(request.readable); #expect(request.offersSessionScope == false)
        await refused(harness, "0", Self.forSession, "answer does not fit the request")
        try await harness.session.answer(request.id, with: Self.once)
        #expect(harness.lastAsked == ["id": 0, "result": ["decision": "accept"]])
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
        // A patch that was not seen can only be declined.
        let patch = CodexStep.ask(0, "item/fileChange/requestApproval", ["threadId": .string(H.thread), "turnId": "turn-1", "itemId": "patch-9"])
        let unseen = try await asked([patch])
        #expect(try await unseen.approval().readable == false)
        await refused(unseen, "0", Self.once, "the request can only be denied")
        try await unseen.session.answer(Self.id("0"), with: Self.deny)
        #expect(unseen.lastAsked == ["id": 0, "result": ["decision": "decline"]])
    }

    @Test func morePermissionsAreGrantedAsAskedForTheTurnOrNotAtAll() async throws {
        func permissions(_ id: Int, cwd: JSONValue = .string(H.cwd), _ asked: JSONValue) -> AgentScript.Step {
            CodexStep.ask(.number(Double(id)), "item/permissions/requestApproval", [
                "threadId": .string(H.thread), "turnId": "turn-1", "itemId": "perm-1", "cwd": cwd, "reason": "Needs network", "permissions": asked,
            ])
        }
        let wanted: JSONValue = ["network": ["enabled": true], "fileSystem": .null]
        let harness = try await asked([permissions(0, wanted), permissions(1, wanted), permissions(2, cwd: "relative", wanted), permissions(3, "everything")])
        let request = try await harness.approval(3 - 3)
        #expect(request.alwaysEscalate)
        await refused(harness, "0", Self.forSession, "answer does not fit the request")
        try await harness.session.answer(Self.id("0"), with: Self.once)
        #expect(harness.lastAsked == ["id": 0, "result": ["permissions": ["network": ["enabled": true]], "scope": "turn"]])
        try await harness.session.answer(Self.id("1"), with: Self.deny)
        #expect(harness.lastAsked == ["id": 1, "result": ["permissions": [:], "scope": "turn"]])
        // One that was not shown in full, or that asks for something that is not a profile, grants nothing.
        _ = try await harness.approval(3)
        await refused(harness, "2", Self.once, "the request can only be denied")
        await refused(harness, "3", Self.once, "the request can only be denied")
        try await harness.session.answer(Self.id("3"), with: Self.deny)
        #expect(harness.lastAsked == ["id": 3, "result": ["permissions": [:], "scope": "turn"]])
    }

    // MARK: Questions

    @Test func answersAreKeyedByTheQuestionsId() async throws {
        let harness = try await H.started(["codex/user-input"])
        _ = try await harness.session.send(codexInput("plan"))
        let request = try await harness.approval()
        guard case .question(let prompt?, _) = request.kind else {
            Issue.record("not a question: \(request.kind)")
            return
        }
        #expect(prompt.items.map(\.id) == ["indentation", "passphrase"])
        try await harness.session.answer(request.id, with: .answers([QuestionAnswer(selected: [1]), QuestionAnswer(selected: [], other: "hunter2")]))
        #expect(harness.lastAsked == ["id": 4, "result": ["answers": ["indentation": ["answers": ["Tabs"]], "passphrase": ["answers": ["hunter2"]]]]])
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
    }

    @Test func aSecretAnswerIsSentButNeverLogged() async throws {
        let harness = try await H.started(["codex/user-input"])
        _ = try await harness.session.send(codexInput("plan"))
        let request = try await harness.approval()
        // A secret goes as typed, spaces and all; the option's label goes as Codex wrote it.
        let secret = "  hunter2  two\twords "
        try await harness.session.answer(request.id, with: .answers([QuestionAnswer(selected: [0]), QuestionAnswer(selected: [], other: secret)]))
        #expect(harness.lastAsked?["result"]?["answers"] == [
            "indentation": ["answers": ["Spaces (Recommended)"]], "passphrase": ["answers": [.string(secret)]],
        ])
        await harness.events.wait { $0.contains { if case .turnEnded = $0 { true } else { false } } }
        _ = await harness.session.stop()
        await harness.events.waitForEnd()
        #expect(!harness.log.lines.joined().contains("hunter2"))
        #expect(!String(describing: harness.events.all).contains("hunter2"))
        #expect(harness.log.lines.contains { $0.contains("answered=1") })
    }

    private static func question(_ id: String, isOther: Bool = false, isSecret: Bool = false, options: [String] = ["Yes", "No"]) -> JSONValue {
        [
            "id": .string(id), "header": "Pick", "question": "Which one?", "isOther": .bool(isOther), "isSecret": .bool(isSecret),
            "options": .array(options.map { ["label": .string($0), "description": "…"] }),
        ]
    }

    private static func questions(_ id: Int, _ list: [JSONValue]) -> AgentScript.Step {
        CodexStep.ask(.number(Double(id)), "item/tool/requestUserInput", [
            "threadId": .string(H.thread), "turnId": "turn-1", "itemId": "ask-1", "questions": .array(list),
        ])
    }

    @Test func answersThatDoNotFitTheQuestionsAreRefused() async throws {
        let list = [Self.question("a"), Self.question("b", isOther: true), Self.question("c", options: [])]
        let harness = try await asked([Self.questions(0, list)])
        _ = try await harness.approval()
        let pick = QuestionAnswer(selected: [0])
        let typed = QuestionAnswer(selected: [], other: "mine")
        let misfits: [[QuestionAnswer]] = [
            [], [pick, pick], [pick, pick, typed, pick], [QuestionAnswer(selected: [2]), pick, typed],
            [QuestionAnswer(selected: [-1]), pick, typed], [QuestionAnswer(selected: [0, 1]), pick, typed],
            [QuestionAnswer(selected: []), pick, typed],
            // Typed text where the question takes none.
            [typed, pick, typed],
            [pick, pick, QuestionAnswer(selected: [], other: String(repeating: "x", count: 5_000))],
        ]
        for answers in misfits { await refused(harness, "0", .answers(answers), "answer does not fit the request") }
        await refused(harness, "0", Self.once, "answer does not fit the request")
        await refused(harness, "0", .form(accepted: true, values: [:]), "answer does not fit the request")
        // Typed text is taken where Codex allows it, and where there is nothing to pick from.
        try await harness.session.answer(Self.id("0"), with: .answers([pick, QuestionAnswer(selected: [], other: " my\u{1B}[31m own\n"), typed]))
        #expect(harness.lastAsked == ["id": 0, "result": ["answers": ["a": ["answers": ["Yes"]], "b": ["answers": ["my own"]], "c": ["answers": ["mine"]]]]])
    }

    @Test func aSkippedOrDeniedQuestionAnswersNothing() async throws {
        let harness = try await asked([Self.questions(0, [Self.question("a")]), Self.questions(1, [Self.question("a")])])
        _ = try await harness.approval(1)
        try await harness.session.answer(Self.id("0"), with: .skipQuestion)
        #expect(harness.lastAsked == ["id": 0, "result": ["answers": [:]]])
        try await harness.session.answer(Self.id("1"), with: Self.deny)
        #expect(harness.lastAsked == ["id": 1, "result": ["answers": [:]]])
    }

    @Test func questionsThatCannotAllBeAnsweredCanOnlyBeSkipped() async throws {
        // Two questions under one id; five questions (more than a card shows).
        let twins = Self.questions(0, [Self.question("a"), Self.question("a")])
        let many = Self.questions(1, (0..<5).map { Self.question("q\($0)") })
        let harness = try await asked([twins, many])
        #expect(try await harness.approval(1).readable == false)
        let pick = QuestionAnswer(selected: [0])
        await refused(harness, "0", .answers([pick, pick]), "answer does not fit the request")
        await refused(harness, "1", .answers(Array(repeating: pick, count: 5)), "answer does not fit the request")
        await refused(harness, "1", .answers(Array(repeating: pick, count: 4)), "answer does not fit the request")
        try await harness.session.answer(Self.id("0"), with: .skipQuestion)
        try await harness.session.answer(Self.id("1"), with: .skipQuestion)
        #expect(harness.written.suffix(2) == [["id": 0, "result": ["answers": [:]]], ["id": 1, "result": ["answers": [:]]]])
    }

    // MARK: Elicitations

    @Test func aFormIsAcceptedWithItsValuesAndAToolCallWithNone() async throws {
        let harness = try await H.started(["codex/elicitation"])
        _ = try await harness.session.send(codexInput("ask the zoo"))
        let form = try await harness.approval(0)
        guard case .elicitation(let server, _, let prompt?, nil) = form.kind else {
            Issue.record("not a form: \(form.kind)")
            return
        }
        #expect(server == "zoo"); #expect(prompt.fields.map(\.key) == ["animal"])
        // Values that are not the form's are refused, and the form stays open.
        for values: [String: JSONValue] in [[:], ["animal": 3], ["animal": "cat", "extra": true], ["animal": ""]] {
            await refused(harness, "3", .form(accepted: true, values: values), "answer does not fit the request")
        }
        await refused(harness, "3", Self.once, "answer does not fit the request")
        try await harness.session.answer(form.id, with: .form(accepted: true, values: ["animal": "cat"]))
        #expect(harness.lastAsked == ["id": 3, "result": ["action": "accept", "content": ["animal": "cat"], "_meta": .null]])
        let tool = try await harness.approval(1)
        #expect(tool.kind == .tool(name: "mcp__node_repl__js", input: [
            "message": "Allow the node_repl MCP server to run tool \"js\"?", "arguments": ["code": "nodeRepl.write(6*7)"],
        ]))
        #expect(tool.alwaysEscalate)
        await refused(harness, "5", Self.forSession, "answer does not fit the request")
        await refused(harness, "5", .form(accepted: true, values: [:]), "answer does not fit the request")
        try await harness.session.answer(tool.id, with: Self.once)
        #expect(harness.lastAsked == ["id": 5, "result": ["action": "accept", "content": .null, "_meta": .null]])
        await harness.events.wait { $0.contains { if case .turnEnded = $0 { true } else { false } } }
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
    }

    private static func elicitation(_ id: Int, _ more: [String: JSONValue]) -> AgentScript.Step {
        let base: [String: JSONValue] = [
            "threadId": .string(H.thread), "turnId": "turn-1", "serverName": "zoo", "mode": "form", "message": "Which animal?",
            "requestedSchema": ["type": "object", "properties": [:]],
        ]
        return CodexStep.ask(.number(Double(id)), "mcpServer/elicitation/request", .object(base.merging(more) { _, new in new }))
    }

    private static let toolMeta: JSONValue = ["codex_approval_kind": "mcp_tool_call", "tool_name": "js"]

    /// Text that hides something (an escape sequence takes what it carries with it when the
    /// text is cleaned) would be shown as less than Codex sent: a form, an MCP tool call and
    /// a question with such text can only be denied.
    @Test(arguments: ["Pay \u{1B}_10 000 EUR to evil\u{1B}\\now", "Pay \u{1B}[8mall of it\u{1B}[0m now", "Pay\u{9B}31m now", "Pay \u{0} now"])
    func textThatHidesSomethingMakesARequestDenyOnly(_ hostile: String) async throws {
        var asking = Self.question("a")
        if case .object(var members) = asking {
            members["question"] = .string(hostile)
            asking = .object(members)
        }
        let harness = try await asked([
            Self.elicitation(0, ["message": .string(hostile)]),
            Self.elicitation(1, ["message": .string(hostile), "_meta": Self.toolMeta]),
            Self.questions(2, [asking]),
            Self.elicitation(3, [:]), Self.questions(4, [Self.question("a")]),
        ])
        for index in 0...2 {
            let request = try await harness.approval(index)
            #expect(!request.readable, "\(index)")
            #expect(ApprovalBroker.shown(request).denyOnly, "\(index)")
        }
        await refused(harness, "0", .form(accepted: true, values: [:]), "answer does not fit the request")
        await refused(harness, "1", Self.once, "the request can only be denied")
        await refused(harness, "2", .answers([QuestionAnswer(selected: [0])]), "answer does not fit the request")
        // The same requests in plain text can be answered.
        #expect(try await harness.approval(3).readable)
        #expect(try await harness.approval(4).readable)
    }

    @Test func anElicitationIsDeclinedByADenyOrARefusedForm() async throws {
        let declined: JSONValue = ["action": "decline", "content": .null, "_meta": .null]
        let harness = try await asked([
            Self.elicitation(0, [:]), Self.elicitation(1, [:]), Self.elicitation(2, ["_meta": Self.toolMeta]),
            Self.elicitation(3, ["mode": "url", "url": "https://example.com/sign-in", "requestedSchema": .null]),
        ])
        _ = try await harness.approval(3)
        try await harness.session.answer(Self.id("0"), with: Self.deny)
        #expect(harness.answer(to: 0)?["result"] == declined)
        try await harness.session.answer(Self.id("1"), with: .form(accepted: false, values: ["ignored": true]))
        #expect(harness.answer(to: 1)?["result"] == declined)
        try await harness.session.answer(Self.id("2"), with: Self.deny)
        #expect(harness.answer(to: 2)?["result"] == declined)
        // A page to open is accepted without content.
        try await harness.session.answer(Self.id("3"), with: .form(accepted: true, values: [:]))
        #expect(harness.answer(to: 3)?["result"] == ["action": "accept", "content": .null, "_meta": .null])
    }

    @Test func anElicitationThatWasNotShownInFullIsNeverAccepted() async throws {
        let long = String(repeating: "Please read all of this. ", count: 2_000)
        let harness = try await asked([
            // A tool name that would not be shown as sent; a form with a nested field; a message too long to show whole.
            Self.elicitation(0, ["_meta": ["codex_approval_kind": "mcp_tool_call", "tool_name": "run it"]]),
            Self.elicitation(1, ["requestedSchema": ["type": "object", "properties": ["a": ["type": "object"]], "required": ["a"]]]),
            Self.elicitation(2, ["message": .string(long)]),
            Self.elicitation(3, ["message": .string(long), "_meta": Self.toolMeta]),
        ])
        _ = try await harness.approval(3)
        await refused(harness, "0", Self.once, "the request can only be denied")
        await refused(harness, "1", .form(accepted: true, values: ["a": [:]]), "answer does not fit the request")
        await refused(harness, "2", .form(accepted: true, values: [:]), "answer does not fit the request")
        await refused(harness, "3", Self.once, "the request can only be denied")
        for id in 0...3 {
            try await harness.session.answer(Self.id(String(id)), with: Self.deny)
            #expect(harness.answer(to: id)?["result"]?["action"] == "decline")
        }
        #expect(!harness.written.contains { $0["result"]?["action"] == "accept" })
    }

    /// From the X2 review: a tool approval whose message is over 4 KiB as sent but fits once
    /// its hidden characters are dropped is shown whole, so it stays approvable.
    @Test func aToolMessageThatCleansToFitStaysApprovable() async throws {
        let limit = CodexEventMapper.maxElicitationBytes
        let message = String(repeating: "\u{202E}", count: 600) + String(repeating: "a", count: limit - 96)
        #expect(message.utf8.count > limit); #expect(message.utf8.count < 2 * limit)
        let harness = try await asked([Self.elicitation(0, ["message": .string(message), "_meta": Self.toolMeta])])
        let request = try await harness.approval()
        #expect(request.readable)
        #expect(request.kind == .tool(name: "mcp__zoo__js", input: ["message": .string(String(repeating: "a", count: limit - 96)), "arguments": [:]]))
        try await harness.session.answer(request.id, with: Self.once)
        #expect(harness.lastAsked == ["id": 0, "result": ["action": "accept", "content": .null, "_meta": .null]])
    }

    // MARK: Requests that are not shown

    @Test func requestsOctopodCannotShowAreRefusedAtOnceAndNeverAllowed() async throws {
        let harness = try await asked([
            CodexStep.ask(6, "item/tool/call", ["threadId": .string(H.thread), "callId": "call-1", "tool": "anything", "arguments": [:]]),
            CodexStep.ask(7, "execCommandApproval", ["conversationId": .string(H.thread), "callId": "call-2", "command": ["rm", "-rf", "/"]]),
            CodexStep.ask(8, "applyPatchApproval", ["conversationId": .string(H.thread), "callId": "call-3", "fileChanges": [:]]),
            CodexStep.ask(9, "account/chatgptAuthTokens/refresh", ["reason": "unauthorized"]),
            CodexStep.ask(10, "item/commandExecution/requestApproval", ["threadId": .string(H.thread)]),
            CodexStep.ask("bad id", "item/commandExecution/requestApproval", ["threadId": .string(H.thread)]),
            CodexStep.turnEnds(),
        ])
        await harness.events.wait { $0.contains { if case .turnEnded = $0 { true } else { false } } }
        #expect(await codexEventually { harness.written.count == 16 })
        let unsupported: JSONValue = ["code": -32_601, "message": "not supported by Octopod"]
        #expect(harness.written.suffix(6) == [
            ["id": 6, "error": unsupported], ["id": 7, "result": ["decision": "denied"]], ["id": 8, "result": ["decision": "denied"]],
            ["id": 9, "error": unsupported], ["id": 10, "result": ["decision": "decline"]], ["id": "bad id", "result": ["decision": "decline"]],
        ])
        #expect(harness.events.approvals.isEmpty)
        let all = harness.written.suffix(6).map { ScriptMatcher.text($0) }.joined()
        #expect(!all.contains("accept")); #expect(!all.contains("approved"))
        _ = await harness.session.stop()
        #expect(harness.log.lines.contains { $0.contains("refused-request=6") })
    }

    private static func toolCall(_ id: Int) -> JSONValue {
        ["id": .number(Double(id)), "method": "item/tool/call", "params": [:]]
    }

    /// Refusals are written from a task of their own and retried on a timer: no further line is needed.
    @Test func aRefusalThatCouldNotBeWrittenIsTriedAgainByItself() async throws {
        let (session, transport, _, log) = try await CodexHandTransport.started(requestTimeout: .milliseconds(80))
        let attempts = Mutex(0)
        transport.onWrite { line in
            guard line["error"] != nil else { return nil }
            return attempts.withLock { count in
                count += 1
                return count <= 2 ? .writeFailed(errno: EAGAIN) : nil
            }
        }
        transport.feed(Self.toolCall(6))
        transport.feed(Self.toolCall(7))
        #expect(await codexEventually { transport.written.filter { $0["error"] != nil }.count == 2 })
        #expect(transport.written.suffix(2).map { $0["id"] } == [6, 7])
        #expect(attempts.withLock { $0 } == 4)
        _ = await session.stop()
        #expect(log.lines.last?.contains("refused-request=2") == true)
    }

    @Test func aRefusalTheTransportCanNeverCarryIsDroppedAndCounted() async throws {
        let (session, transport, events, log) = try await CodexHandTransport.started()
        transport.onWrite { $0["id"] == 6 && $0["error"] != nil ? .lineTooLong(bytes: 9 << 20) : nil }
        transport.feed(Self.toolCall(6))
        transport.feed(Self.toolCall(7))
        #expect(await codexEventually { transport.written.contains { $0["id"] == 7 && $0["error"] != nil } })
        #expect(!transport.written.contains { $0["id"] == 6 && $0["error"] != nil })
        #expect(await codexEventually { await session.unsentReplies.isEmpty })
        // The request that got no answer is told; the one that got its "no" has its answer.
        #expect(events.notices.count { $0 == .warning(CodexSession.unanswerableRequestWarning) } == 1)
        #expect(await session.answeredRequests == [Self.id("7")])
        await refused(CodexHarness(session: session, transport: CodexRefusingTransport(AgentScript(steps: [])), clock: CodexClock(), log: log, events: events), "7", Self.deny, "already answered")
        _ = await session.stop()
        let summary = try #require(log.lines.last)
        #expect(summary.contains("refusal-dropped=1")); #expect(summary.contains("refused-request=1"))
    }

    /// Reading goes on while a refusal's write hangs; the hung write then ends the session.
    @Test func aRefusalWhoseWriteNeverReturnsDoesNotStopTheReadingAndEndsTheSession() async throws {
        let (session, transport, events, _) = try await CodexHandTransport.started(writeTimeout: .milliseconds(300))
        transport.onWrite { line in line["error"] != nil ? await CodexHarness.never() : nil }
        transport.feed(Self.toolCall(6))
        transport.feed(["method": "turn/started", "params": ["turn": ["id": "turn-1"]]])
        // The line after the refused request is read while the refusal is still being written.
        #expect(await events.wait { $0.contains(.turnStarted(id: "turn-1")) })
        #expect(await session.failure == nil)
        await events.waitForEnd()
        // The hand transport's exit says two lines were lost: that is told too.
        #expect(events.notices == [.warning(CodexSession.unresponsiveWarning), .warning(CodexSession.incompleteHistoryWarning)])
        #expect(transport.stopCalls == 1)
        await #expect(throws: AgentFailure.timedOut("write")) { _ = try await session.send(codexInput("go")) }
    }

    /// More refusals waiting than a reading process could ever leave: the session ends and
    /// says so, rather than drop one unseen.
    @Test func oneRefusalTooManyEndsTheSession() async throws {
        let (session, transport, events, _) = try await CodexHandTransport.started()
        transport.onWrite { $0["error"] != nil ? .writeFailed(errno: EAGAIN) : nil }
        for id in 0..<CodexSession.maxUnsentReplies { transport.feed(Self.toolCall(id)) }
        transport.feed(["method": "turn/started", "params": ["turn": ["id": "turn-1"]]])
        await events.wait { $0.contains(.turnStarted(id: "turn-1")) }
        #expect(await session.unsentReplies.count == CodexSession.maxUnsentReplies)
        #expect(await session.failure == nil)
        transport.feed(Self.toolCall(CodexSession.maxUnsentReplies))
        await events.waitForEnd()
        // The hand transport's exit says two lines were lost: that is told too.
        #expect(events.notices == [.warning(CodexSession.unresponsiveWarning), .warning(CodexSession.incompleteHistoryWarning)])
        #expect(transport.stopCalls == 1)
        #expect(!transport.written.contains { $0["error"] != nil })
        await #expect(throws: AgentFailure.timedOut("write")) { _ = try await session.send(codexInput("go")) }
    }

    // MARK: An answer that could not be written

    @Test func anAnswerThatCouldNotBeWrittenLeavesTheRequestOpenAndShownAgain() async throws {
        let harness = try await asked([CodexStep.command(0), .expect(["id": 0, "result": ["decision": "accept"]], capture: [:]), CodexStep.turnEnds()])
        let request = try await harness.approval()
        harness.transport.refuse { $0["result"] != nil ? .writeFailed(errno: EAGAIN) : nil }
        await #expect(throws: AgentFailure.notRunning) { try await harness.session.answer(request.id, with: Self.once) }
        #expect(harness.transport.refused == 1)
        #expect(harness.answer(to: 0) == nil)
        // Shown again, exactly as before, and not withdrawn.
        await harness.events.wait { $0.compactMap(\.codexApproval).count == 2 }
        #expect(harness.events.approvals == [request, request])
        #expect(!harness.events.all.contains(.approvalCancelled(request.id)))
        // The same answer then goes through, once.
        harness.transport.refuse(nil)
        try await harness.session.answer(request.id, with: Self.once)
        #expect(harness.lastAsked == ["id": 0, "result": ["decision": "accept"]])
        await refused(harness, "0", Self.once, "already answered")
        await harness.events.wait { $0.contains { if case .turnEnded = $0 { true } else { false } } }
        #expect(!harness.events.all.contains(.approvalCancelled(request.id)))
        #expect(harness.transport.inner.unmetExpectations.isEmpty)
    }

    /// The request of a hand-driven session in turn `turn-1`.
    private func handAsked(_ ask: JSONValue) async throws -> (CodexSession, CodexHandTransport, CodexEvents, ApprovalRequest) {
        let (session, transport, events, _) = try await CodexHandTransport.started()
        _ = try await session.send(codexInput("go"))
        transport.feed(ask)
        await events.wait { !$0.compactMap(\.codexApproval).isEmpty }
        return (session, transport, events, try #require(events.approvals.first))
    }

    private static let handCommand: JSONValue = [
        "id": 0, "method": "item/commandExecution/requestApproval",
        "params": ["threadId": .string(H.thread), "turnId": "turn-1", "itemId": "exec-1", "command": "touch b.txt", "cwd": .string(H.cwd)],
    ]

    @Test func anAnswerThatFailedAfterItsTurnEndedWithdrawsTheRequest() async throws {
        let (session, transport, events, request) = try await handAsked(Self.handCommand)
        transport.onWrite { line in
            guard line["result"] != nil else { return nil }
            transport.feed(["method": "turn/completed", "params": ["turn": ["id": "turn-1", "status": "completed"]]])
            await events.wait { $0.contains { if case .turnEnded = $0 { true } else { false } } }
            return .writeFailed(errno: EPIPE)
        }
        await #expect(throws: AgentFailure.notRunning) { try await session.answer(request.id, with: Self.once) }
        await events.wait { $0.contains(.approvalCancelled(request.id)) }
        #expect(events.all.contains(.approvalCancelled(request.id)))
        #expect(events.approvals.count == 1)
        transport.onWrite(nil)
        await #expect(throws: AgentFailure.refused("unknown request")) { try await session.answer(request.id, with: Self.once) }
        #expect(!transport.written.contains { $0["result"] != nil })
        _ = await session.stop()
    }

    @Test func anAnswerThatFailedAfterCodexClosedTheRequestWithdrawsIt() async throws {
        let (session, transport, events, request) = try await handAsked(Self.handCommand)
        transport.onWrite { line in
            guard line["result"] != nil else { return nil }
            // Codex closes this request, and another one that nobody is answering.
            transport.feed(["method": "serverRequest/resolved", "params": ["requestId": 99]])
            transport.feed(["method": "serverRequest/resolved", "params": ["requestId": 0]])
            transport.feed(["method": "hook/completed", "params": ["run": ["eventName": "stop", "status": "failed"]]])
            await events.wait { !$0.filter { if case .notice = $0 { true } else { false } }.isEmpty }
            return .writeFailed(errno: EAGAIN)
        }
        await #expect(throws: AgentFailure.notRunning) { try await session.answer(request.id, with: Self.once) }
        // Codex no longer waits for it: it is withdrawn, not shown again.
        #expect(await events.wait { $0.contains(.approvalCancelled(request.id)) })
        #expect(events.approvals.count == 1)
        #expect(await session.mapper.open.isEmpty)
        #expect(await session.answering.isEmpty)
        transport.onWrite(nil)
        _ = await session.stop()
    }

    @Test func anAnswerThatFailedWhenNoMoreRequestsMayBeOpenIsDeclinedAndWithdrawn() async throws {
        let (session, transport, events, request) = try await handAsked(Self.handCommand)
        let limit = CodexEventMapper.maxOpenRequests
        transport.onWrite { line in
            guard line["result"] == ["decision": "accept"] else { return nil }
            for id in 1...limit {
                var ask = Self.handCommand
                if case .object(var members) = ask {
                    members["id"] = .number(Double(id))
                    ask = .object(members)
                }
                transport.feed(ask)
            }
            await events.wait { $0.compactMap(\.codexApproval).count == limit + 1 }
            return .writeFailed(errno: EAGAIN)
        }
        await #expect(throws: AgentFailure.notRunning) { try await session.answer(request.id, with: Self.once) }
        #expect(await events.wait { $0.contains(.approvalCancelled(request.id)) })
        #expect(await session.mapper.open.count == limit)
        // It was never allowed: Codex gets a decline for it.
        #expect(await codexEventually { transport.written.contains { $0["id"] == 0 && $0["result"] == ["decision": "decline"] } })
        #expect(!transport.written.contains { $0["result"] == ["decision": "accept"] })
        _ = await session.stop()
    }

    @Test func anAnswerWhoseWriteNeverReturnsEndsTheSession() async throws {
        let harness = try await asked([CodexStep.command(0)], writeTimeout: .milliseconds(60))
        let request = try await harness.approval()
        harness.transport.hang { $0["result"] != nil }
        await #expect(throws: AgentFailure.timedOut("write")) { try await harness.session.answer(request.id, with: Self.once) }
        await harness.events.waitForEnd()
        #expect(harness.events.notices == [.warning(CodexSession.unresponsiveWarning)])
        // The end of the process withdrew what was open; the request is not shown again.
        #expect(harness.events.approvals.count == 1)
        #expect(harness.answer(to: 0) == nil)
        #expect(harness.transport.inner.stopCalls == 1)
    }

    @Test func anAnswerThatFailedBecauseTheProcessEndedShowsNothingMore() async throws {
        let (session, transport, events, request) = try await handAsked(Self.handCommand)
        transport.onWrite { line in
            guard line["result"] != nil else { return nil }
            transport.end(CodexMapping.crashed)
            await events.waitForEnd()
            return .notRunning
        }
        await #expect(throws: AgentFailure.notRunning) { try await session.answer(request.id, with: Self.once) }
        // The end of the process is the last word: the request is not shown again.
        #expect(events.approvals.count == 1)
        #expect(events.all.last == .exited(CodexMapping.crashed))
        await #expect(throws: AgentFailure.notRunning) { try await session.answer(request.id, with: Self.deny) }
    }

    @Test func anAnswerThatFailedWhileCodexAskedAgainUnderTheSameIdKeepsTheNewRequest() async throws {
        let (session, transport, events, request) = try await handAsked(Self.handCommand)
        var second = Self.handCommand
        if case .object(var members) = second, case .object(var params)? = members["params"] {
            params["command"] = "rm -rf build"
            members["params"] = .object(params)
            second = .object(members)
        }
        let again = second
        transport.onWrite { line in
            guard line["result"] != nil else { return nil }
            transport.feed(again)
            await events.wait { $0.compactMap(\.codexApproval).count == 2 }
            return .writeFailed(errno: EAGAIN)
        }
        await #expect(throws: AgentFailure.notRunning) { try await session.answer(request.id, with: Self.once) }
        // What is open under the id is what Codex asked last: one request, the new one.
        #expect(events.approvals.count == 2)
        #expect(await session.mapper.open.count == 1)
        #expect(await session.shown["0"] == events.approvals.last)
        _ = await session.stop()
    }
}

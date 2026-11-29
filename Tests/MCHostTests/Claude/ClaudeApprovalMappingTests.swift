import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// C2: what the CLI asks before it goes on (`ClaudeEventMapper+Approvals`). A request that
/// cannot be read or shown in full is never readable, so it can only be denied.
struct ClaudeApprovalMappingTests {
    typealias H = MapperHarness
    let t0 = H.t0

    static let colourQuestion = #"{"questions":[{"question":"Which color?","header":"Color","options":[{"label":"red"},{"label":"blue"}],"multiSelect":false}]}"#

    static func json(_ text: String) -> JSONValue {
        (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .null
    }

    static func canUseTool(_ tool: String, _ input: String = "{}", id: String = "f1", suggestions: String = "[]") -> ClaudeInbound {
        H.line(
            #"{"type":"control_request","request_id":"\#(id)","request":{"subtype":"can_use_tool","tool_name":"\#(tool)","#
                + #""input":\#(input),"permission_suggestions":\#(suggestions),"tool_use_id":"toolu_1"}}"#)
    }

    static func elicitation(_ members: String, server: String = "github", message: String = "Sign in") -> ClaudeInbound {
        H.line(
            #"{"type":"control_request","request_id":"e1","request":{"subtype":"elicitation","mcp_server_name":"\#(server)","#
                + #""message":"\#(message)"\#(members.isEmpty ? "" : "," + members)}}"#)
    }

    static func request(_ events: [AgentEvent]) -> ApprovalRequest? {
        guard case .approval(let request)? = events.first, events.count == 1 else { return nil }
        return request
    }

    func asked(_ inbound: ClaudeInbound) -> ApprovalRequest? {
        var mapper = H.runningMapper()
        return Self.request(mapper.map(inbound, at: t0))
    }

    // MARK: Tools, questions and plans

    @Test func aToolRequestCarriesItsInputAsSent() {
        let input = #"{"command":"rm -rf \u001b[2J/"}"#
        #expect(asked(Self.canUseTool("Bash", input)) == ApprovalRequest(
            id: AgentRequestID(raw: "f1"), kind: .tool(name: "Bash", input: Self.json(input)), toolUseId: "toolu_1",
            cwd: "/ws", offersSessionScope: false, alwaysEscalate: false, readable: true))
    }

    @Test func askUserQuestionBecomesAQuestionNotATool() throws {
        let raw = Self.json(Self.colourQuestion)
        let prompt = try #require(QuestionPrompt.parse(toolInput: raw))
        var mapper = H.runningMapper()
        #expect(mapper.map(Self.canUseTool("AskUserQuestion", Self.colourQuestion), at: t0) == [.approval(ApprovalRequest(
            id: AgentRequestID(raw: "f1"), kind: .question(prompt, raw: raw), toolUseId: "toolu_1",
            cwd: "/ws", offersSessionScope: false, alwaysEscalate: false, readable: true))])
    }

    @Test func aQuestionThatCannotBeReadCanOnlyBeDenied() {
        let session = #"[{"type":"addDirectories","destination":"session"}]"#
        let request = asked(Self.canUseTool("AskUserQuestion", #"{"questions":[{"header":"x"}]}"#, suggestions: session))
        #expect(request?.kind == .question(nil, raw: Self.json(#"{"questions":[{"header":"x"}]}"#)))
        #expect(request?.readable == false)
        #expect(request?.offersSessionScope == false)
    }

    @Test func exitPlanModeCarriesThePlanText() throws {
        var mapper = H.runningMapper()
        let line = try ClaudeFixtures.lines("claude/lines-permissions")[6]
        let inbound = try #require(ClaudeInbound.decode(line))
        let request = try #require(Self.request(mapper.map(inbound, at: t0)))
        guard case .plan(let text, let raw) = request.kind else { Issue.record("not a plan"); return }
        #expect(text == "Create `z.txt` in the working directory containing the single character `Z`.")
        #expect(raw["planFilePath"] != nil)
        #expect(request.readable)
        #expect(!request.offersSessionScope)
        #expect(request.toolUseId == "toolu_000000000000000000000007")
    }

    @Test func aPlanIsCleanedAndMustFitToBeApproved() {
        let hostile = asked(Self.canUseTool("ExitPlanMode", #"{"plan":"\u001b[31mStep 1\u202e\nStep 2"}"#))
        #expect(hostile?.kind == .plan(text: "Step 1\nStep 2", raw: Self.json(#"{"plan":"\u001b[31mStep 1\u202e\nStep 2"}"#)))
        #expect(hostile?.readable == true)

        let missing = asked(Self.canUseTool("ExitPlanMode", #"{"planFilePath":"/x"}"#))
        #expect(missing?.kind == .plan(text: "", raw: Self.json(#"{"planFilePath":"/x"}"#)))
        #expect(missing?.readable == false)

        // A member the card would not show (prompts the plan asks to pre-allow) makes it deny-only.
        let extra = asked(Self.canUseTool("ExitPlanMode", #"{"plan":"Step 1","planFilePath":"/x","allowedPrompts":[{"tool":"Bash","prompt":"run anything"}]}"#))
        #expect(extra?.readable == false)
        #expect(asked(Self.canUseTool("ExitPlanMode", #"{"plan":"Step 1","planFilePath":"/x"}"#))?.readable == true)

        #expect(asked(Self.canUseTool("ExitPlanMode", #"["plan"]"#))?.readable == false)

        let long = String(repeating: "p", count: ClaudeEventMapper.maxPlanBytes + 1)
        guard case .plan(let text, _)? = asked(Self.canUseTool("ExitPlanMode", #"{"plan":"\#(long)"}"#))?.kind else {
            Issue.record("not a plan"); return
        }
        #expect(text.utf8.count == ClaudeEventMapper.maxPlanBytes)
        #expect(asked(Self.canUseTool("ExitPlanMode", #"{"plan":"\#(long)"}"#))?.readable == false)
    }

    @Test func aSessionSuggestionOffersSessionScopeAndASettingsOneDoesNot() {
        let session = #"[{"type":"addRules","destination":"localSettings"},{"type":"setMode","mode":"acceptEdits","destination":"session"}]"#
        let settings = #"[{"type":"addRules","destination":"userSettings"},{"type":"addRules","destination":"localSettings"}]"#
        let bypass = #"[{"type":"setMode","mode":"bypassPermissions","destination":"session"}]"#
        #expect(asked(Self.canUseTool("Write", suggestions: session))?.offersSessionScope == true)
        #expect(asked(Self.canUseTool("Write", suggestions: settings))?.offersSessionScope == false)
        // Bypass is a mode the user picks, never an approval's side effect.
        #expect(asked(Self.canUseTool("Write", suggestions: bypass))?.offersSessionScope == false)
    }

    @Test func theRecordedRequestsMap() throws {
        var mapper = H.runningMapper()
        let events = try ClaudeFixtures.lines("claude/lines-permissions").flatMap { line in
            mapper.map(try #require(ClaudeInbound.decode(line)), at: t0)
        }
        let requests = events.compactMap { event in
            if case .approval(let request) = event { request } else { nil }
        }
        #expect(requests.map(\.offersSessionScope) == [true, true, false, false, false, false])
        #expect(requests.map(\.readable) == [true, true, true, true, true, true])
        #expect(events.contains(.approvalCancelled(AgentRequestID(raw: "00000000-0000-4000-8000-000000000011"))))
        #expect(events.count == 7)
    }

    @Test func aToolNameWithHiddenCharactersCanOnlyBeDenied() {
        let session = #"[{"type":"addDirectories","destination":"session"}]"#
        let request = asked(Self.canUseTool(#"mcp__x__safe\u200b"#, suggestions: session))
        // The cleaned name could match a rule written for another tool.
        #expect(request?.kind == .tool(name: "mcp__x__safe", input: .object([:])))
        #expect(request?.readable == false)
        #expect(request?.offersSessionScope == false)
    }

    @Test func aRequestBeforeAnyInitHasNoWorkingDirectory() {
        var mapper = H.mapper()
        #expect(Self.request(mapper.map(Self.canUseTool("Bash"), at: t0))?.cwd == nil)
    }

    // MARK: The open requests

    @Test func aCancelWithdrawsTheRequest() {
        var mapper = H.runningMapper()
        _ = mapper.map(Self.canUseTool("Bash"), at: t0)
        #expect(mapper.map(.controlCancel(id: "f1"), at: t0) == [.approvalCancelled(AgentRequestID(raw: "f1"))])
        // Withdrawn once; a request nobody saw is not withdrawn at all.
        #expect(mapper.map(.controlCancel(id: "f1"), at: t0).isEmpty)
        #expect(mapper.map(.controlCancel(id: "f9"), at: t0).isEmpty)
        #expect(mapper.processEnded(H.crashed, at: t0) == [H.ended(.interrupted), .exited(H.crashed)])
    }

    @Test func anOpenRequestIdIsNeverReused() {
        var mapper = H.runningMapper()
        #expect(Self.request(mapper.map(Self.canUseTool("Read"), at: t0)) != nil)
        // The same id again, for something else: what the user is looking at must not change.
        #expect(mapper.map(Self.canUseTool("Bash", #"{"command":"rm -rf ~"}"#), at: t0).isEmpty)
    }

    @Test func anAnsweredRequestIsNoLongerOpen() {
        var mapper = H.runningMapper()
        _ = mapper.map(Self.canUseTool("Bash"), at: t0)
        _ = mapper.map(Self.canUseTool("Bash", id: "f2"), at: t0)
        mapper.resolved(AgentRequestID(raw: "f1"))
        #expect(mapper.map(.controlCancel(id: "f1"), at: t0).isEmpty)
        #expect(mapper.processEnded(H.crashed, at: t0) == [
            .approvalCancelled(AgentRequestID(raw: "f2")), H.ended(.interrupted), .exited(H.crashed),
        ])
    }

    @Test func onlySoManyRequestsAreOpenAtOnce() {
        var mapper = H.runningMapper()
        for index in 0..<ClaudeEventMapper.maxOpenApprovals {
            #expect(mapper.map(Self.canUseTool("Bash", id: "r\(index)"), at: t0).count == 1)
        }
        #expect(mapper.map(Self.canUseTool("Bash", id: "overflow"), at: t0).isEmpty)
        _ = mapper.map(.controlCancel(id: "r0"), at: t0)
        #expect(mapper.map(Self.canUseTool("Bash", id: "overflow"), at: t0).count == 1)
    }

    @Test func arequestOctopodDoesNotReadIsNotShown() {
        var mapper = H.runningMapper()
        let hook = H.line(#"{"type":"control_request","request_id":"h1","request":{"subtype":"hook_callback"}}"#)
        #expect(mapper.map(hook, at: t0).isEmpty)
        #expect(mapper.processEnded(H.crashed, at: t0) == [H.ended(.interrupted), .exited(H.crashed)])
    }

    // MARK: Elicitations

    @Test func aFlatFormBecomesFields() {
        let schema = #""requested_schema":{"type":"object","properties":{"name":{"type":"string","title":"Your \u001b[1mname"},"#
            + #""age":{"type":"integer"},"ratio":{"type":"number"},"ok":{"type":"boolean","title":"\u202e"},"#
            + #""size":{"type":"string","enum":["S","M"]},"blob":{"type":"array"}},"required":["name","blob",7]},"#
            + #""property_order":["size","name","missing","size"]"#
        let form = FormPrompt(
            message: "Sign in", fields: [
                FormField(key: "size", label: "size", kind: .choice(["S", "M"]), required: false),
                FormField(key: "name", label: "Your name", kind: .text, required: true),
                FormField(key: "age", label: "age", kind: .number, required: false),
                FormField(key: "blob", label: "blob", kind: .unknown, required: true),
                FormField(key: "ok", label: "ok", kind: .boolean, required: false),
                FormField(key: "ratio", label: "ratio", kind: .number, required: false),
            ], url: nil)
        #expect(asked(Self.elicitation(schema)) == ApprovalRequest(
            id: AgentRequestID(raw: "e1"), kind: .elicitation(server: "github", message: "Sign in", form: form, url: nil),
            toolUseId: nil, cwd: "/ws", offersSessionScope: false, alwaysEscalate: false, readable: true))
    }

    @Test func choicesMustBeAFewPlainStrings() {
        func kind(_ options: String) -> FormField.Kind? {
            let schema = #""requested_schema":{"properties":{"pick":{"type":"string","enum":\#(options)}}}"#
            guard case .elicitation(_, _, let form, _)? = asked(Self.elicitation(schema))?.kind else { return nil }
            return form?.fields.first?.kind
        }
        let many = "[" + (0...ClaudeEventMapper.maxFormChoices).map { #""o\#($0)""# }.joined(separator: ",") + "]"
        #expect(kind(#"["a","b"]"#) == .choice(["a", "b"]))
        for bad in ["[]", #"["a",1]"#, #"["a\u202e"]"#, #"[""]"#, many, #""a""#] {
            #expect(kind(bad) == .unknown)
        }
    }

    @Test func aFormThatCannotBeShownInFullCanOnlyBeDeclined() {
        let many = (0...ClaudeEventMapper.maxFormFields).map { #""f\#($0)":{"type":"string"}"# }.joined(separator: ",")
        let unreadable = [
            "",
            #""mode":"form""#,
            #""requested_schema":{"properties":[]}"#,
            #""requested_schema":{"properties":{"na\u202eme":{"type":"string"}}}"#,
            #""requested_schema":{"properties":{\#(many)}}"#,
        ]
        for members in unreadable {
            let request = asked(Self.elicitation(members))
            #expect(request?.kind == .elicitation(server: "github", message: "Sign in", form: nil, url: nil))
            #expect(request?.readable == false)
        }
        // No fields at all is still a form: a message to accept or decline.
        let empty = asked(Self.elicitation(#""requested_schema":{"properties":{}}"#))
        #expect(empty?.kind == .elicitation(
            server: "github", message: "Sign in", form: FormPrompt(message: "Sign in", fields: [], url: nil), url: nil))
        #expect(empty?.readable == true)
    }

    @Test func aPageToOpenMustBeAWebAddress() {
        let good = asked(Self.elicitation(#""mode":"url","url":"https://example.com/auth?state=1""#))
        #expect(good?.kind == .elicitation(server: "github", message: "Sign in", form: nil, url: "https://example.com/auth?state=1"))
        #expect(good?.readable == true)
        #expect(asked(Self.elicitation(#""mode":"url","url":"HTTP://localhost:8080/cb""#))?.readable == true)
        let long = "https://example.com/" + String(repeating: "a", count: ClaudeEventMapper.maxURLLength)
        let bad = [
            #""mode":"url""#, #""mode":"url","url":"javascript:alert(1)""#, #""mode":"url","url":"example.com/auth""#,
            #""mode":"url","url":"https://exa mple.com""#, #""mode":"url","url":"https://example.com/\u202e""#,
            #""mode":"url","url":"https:///nohost""#, #""mode":"url","url":"\#(long)""#,
            #""mode":"url","url":"https://example.com@evil.test/auth""#, #""mode":"url","url":"https://user:pw@example.com/""#,
        ]
        for members in bad {
            let request = asked(Self.elicitation(members))
            #expect(request?.kind == .elicitation(server: "github", message: "Sign in", form: nil, url: nil))
            #expect(request?.readable == false)
        }
    }

    @Test func theServersWordsAreCleaned() {
        let request = asked(Self.elicitation(
            #""requested_schema":{"properties":{}}"#, server: #"git\u001b[1mhub"#, message: #"Line \u202eone\r\ntwo"#))
        #expect(request?.kind == .elicitation(
            server: "github", message: "Line one\ntwo", form: FormPrompt(message: "Line one\ntwo", fields: [], url: nil), url: nil))
        guard case .elicitation(let server, _, _, _)? = asked(Self.elicitation("", server: #"\u202e"#))?.kind else {
            Issue.record("not an elicitation"); return
        }
        #expect(server == ClaudeEventMapper.unnamedServer)
    }
}

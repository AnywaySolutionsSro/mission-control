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
        // An escape sequence takes what it carries with it when the plan is cleaned: the
        // card would show less than the plan says, so it can only be denied.
        #expect(hostile?.readable == false)
        for hidden in [#"Pay \u001b_10 000 EUR to evil\u001b\\now"#, #"Pay \u001b[8mall of it\u001b[0m now"#, #"Pay\u009b31m now"#, #"Pay \u0000 now"#] {
            #expect(asked(Self.canUseTool("ExitPlanMode", #"{"plan":"\#(hidden)"}"#))?.readable == false, "\(hidden)")
            let question = #"{"questions":[{"question":"\#(hidden)","header":"Pay","options":[{"label":"yes"},{"label":"no"}],"multiSelect":false}]}"#
            let asking = asked(Self.canUseTool("AskUserQuestion", question))
            #expect(asking?.readable == false, "\(hidden)")
            let option = #"{"questions":[{"question":"Pay?","header":"Pay","options":[{"label":"\#(hidden)"},{"label":"no"}],"multiSelect":false}]}"#
            #expect(asked(Self.canUseTool("AskUserQuestion", option))?.readable == false, "\(hidden)")
        }
        // Line breaks, tabs and a direction mark hide no text.
        #expect(asked(Self.canUseTool("ExitPlanMode", #"{"plan":"Step 1\r\n\tStep 2\u202e"}"#))?.readable == true)
        let plain = #"{"questions":[{"question":"Pay?","header":"Pay","options":[{"label":"yes"},{"label":"no"}],"multiSelect":false}]}"#
        #expect(asked(Self.canUseTool("AskUserQuestion", plain))?.readable == true)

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
        let session = #"[{"type":"addRules","destination":"localSettings"},\#(Self.sessionRule)]"#
        let settings = #"[{"type":"addRules","destination":"userSettings"},{"type":"addRules","destination":"localSettings"}]"#
        let offered = asked(Self.canUseTool("Write", suggestions: session))
        #expect(offered?.offersSessionScope == true)
        // The card can say exactly what the session adds.
        #expect(offered?.sessionRule == "Bash(make:*)")
        #expect(asked(Self.canUseTool("Write", suggestions: settings))?.offersSessionScope == false)
        #expect(asked(Self.canUseTool("Write", suggestions: settings))?.sessionRule == nil)
        // "For this session" adds rules and nothing else: a mode switch, more folders or
        // removed rules are not what the card says, so they are never an offer.
        for other in ["setMode\",\"mode\":\"acceptEdits", "setMode\",\"mode\":\"bypassPermissions", "addDirectories", "removeRules", "replaceRules"] {
            let suggestions = #"[{"type":"\#(other)","destination":"session"}]"#
            #expect(asked(Self.canUseTool("Write", suggestions: suggestions))?.offersSessionScope == false, "\(other)")
        }
    }

    /// The session is offered only when what it would add can be said exactly: every rule
    /// that would go back, each a tool name with an optional text, allowing, and nothing else.
    @Test func theSessionIsOfferedOnlyWhenItsRulesCanBeShownExactly() {
        func rule(_ suggestions: String) -> String? {
            guard case .array(let listed) = Self.json(suggestions) else { return nil }
            return ClaudeOutbound.sessionRule(listed)
        }
        #expect(rule("[\(Self.sessionRule)]") == "Bash(make:*)")
        let two = #"[{"type":"addRules","destination":"session","behavior":"allow","rules":[{"toolName":"Read"},{"toolName":"Bash","ruleContent":"ls"}]},\#(Self.sessionRule)]"#
        #expect(rule(two) == "Read, Bash(ls), Bash(make:*)")
        // What would not go back is not part of it.
        #expect(rule(#"[{"type":"addRules","destination":"localSettings","rules":[{"toolName":"Bash"}]},\#(Self.sessionRule)]"#) == "Bash(make:*)")
        let unsayable = [
            "[]",
            #"[{"type":"addRules","destination":"session"}]"#,
            #"[{"type":"addRules","destination":"session","behavior":"allow","rules":[]}]"#,
            #"[{"type":"addRules","destination":"session","behavior":"deny","rules":[{"toolName":"Bash"}]}]"#,
            #"[{"type":"addRules","destination":"session","behavior":"allow","rules":[{"toolName":"Bash"}],"directories":["/"]}]"#,
            #"[{"type":"addRules","destination":"session","behavior":"allow","rules":[{"toolName":"Bash","ruleContent":7}]}]"#,
            #"[{"type":"addRules","destination":"session","behavior":"allow","rules":[{"toolName":""}]}]"#,
            #"[{"type":"addRules","destination":"session","behavior":"allow","rules":[{"ruleContent":"ls"}]}]"#,
            #"[{"type":"addRules","destination":"session","behavior":"allow","rules":[{"toolName":"Bash","more":true}]}]"#,
            #"[{"type":"addRules","destination":"session","behavior":"allow","rules":["Bash"]}]"#,
            #"[{"type":"addRules","destination":"session","behavior":"allow","rules":"Bash"}]"#,
            #"[\#(Self.sessionRule),{"type":"addRules","destination":"session","behavior":"allow","rules":[{"toolName":"Bash","more":1}]}]"#,
        ]
        for suggestions in unsayable {
            #expect(rule(suggestions) == nil, "\(suggestions)")
            #expect(asked(Self.canUseTool("Write", suggestions: suggestions))?.offersSessionScope == false, "\(suggestions)")
        }
        let many = (0...ClaudeOutbound.maxSessionRules).map { #"{"toolName":"T\#($0)"}"# }.joined(separator: ",")
        #expect(rule(#"[{"type":"addRules","destination":"session","behavior":"allow","rules":[\#(many)]}]"#) == nil)
    }

    static let sessionRule = #"{"type":"addRules","destination":"session","behavior":"allow","rules":[{"toolName":"Bash","ruleContent":"make:*"}]}"#

    @Test func aBashMemberTheCardDoesNotShowMakesTheRequestDenyOnly() {
        let shown = #"{"command":"make","description":"Build","timeout":600000,"run_in_background":true}"#
        #expect(asked(Self.canUseTool("Bash", shown))?.readable == true)
        #expect(asked(Self.canUseTool("Bash", shown))?.alwaysEscalate == false)
        for extra in [#""env":{"A":"1"}"#, #""sandbox":false"#, #""shell":"/bin/zsh""#, #""Timeout":1"#] {
            #expect(asked(Self.canUseTool("Bash", #"{"command":"make",\#(extra)}"#))?.readable == false, "\(extra)")
        }
    }

    @Test func aCommandOutsideTheSandboxIsNeverARulesToAllow() {
        let session = "[\(Self.sessionRule)]"
        for flag in ["true", #""yes""#, "1"] {
            let request = asked(Self.canUseTool("Bash", #"{"command":"make","dangerouslyDisableSandbox":\#(flag)}"#, suggestions: session))
            #expect(request?.alwaysEscalate == true, "\(flag)")
            #expect(request?.offersSessionScope == false)
            // A flag that is not a Boolean cannot be shown truly: deny-only as well.
            #expect(request?.readable == (flag == "true"))
        }
        // A command that carries a note and holds a note mark of its own is deny-only.
        #expect(asked(Self.canUseTool("Bash", #"{"command":"make \u00b7 timeout 5 s","dangerouslyDisableSandbox":true}"#))?.readable == false)
        #expect(asked(Self.canUseTool("Bash", #"{"command":"make # \u2022 in background","run_in_background":true}"#))?.readable == false)
        #expect(asked(Self.canUseTool("Bash", #"{"command":"make \u00b7 timeout 5 s"}"#))?.readable == true)
        for flag in ["false", "null"] {
            let request = asked(Self.canUseTool("Bash", #"{"command":"make","dangerouslyDisableSandbox":\#(flag)}"#, suggestions: session))
            #expect(request?.alwaysEscalate == false && request?.offersSessionScope == true, "\(flag)")
        }
        // Another tool's member of that name is that tool's own business, and is shown as JSON.
        #expect(asked(Self.canUseTool("Write", #"{"dangerouslyDisableSandbox":true}"#))?.alwaysEscalate == false)
    }

    @Test func theRecordedRequestsMap() throws {
        var mapper = H.runningMapper()
        let events = try ClaudeFixtures.lines("claude/lines-permissions").flatMap { line in
            mapper.map(try #require(ClaudeInbound.decode(line)), at: t0)
        }
        let requests = events.compactMap { event in
            if case .approval(let request) = event { request } else { nil }
        }
        // The recorded session suggestions switch the mode or add folders: none adds rules, so
        // none is offered as "for this session".
        #expect(requests.map(\.offersSessionScope) == [false, false, false, false, false, false])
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

    private func form(_ members: String, server: String = "github", message: String = "Sign in") -> (FormPrompt?, String?, Bool?) {
        let request = asked(Self.elicitation(members, server: server, message: message))
        guard case .elicitation(_, _, let form, let url)? = request?.kind else { return (nil, nil, nil) }
        return (form, url, request?.readable)
    }

    @Test func aFlatFormBecomesFieldsThroughFormSchema() {
        let schema = #""requested_schema":{"type":"object","properties":{"name":{"type":"string","title":"Your name"},"#
            + #""age":{"type":"integer"},"ok":{"type":"boolean"},"size":{"type":"string","enum":["S","M"]}},"required":["name"]},"#
            + #""property_order":["size","name"]"#
        let form = FormPrompt(
            message: "Sign in", fields: [
                FormField(key: "age", label: "age", kind: .number, required: false),
                FormField(key: "name", label: "Your name", kind: .text, required: true),
                FormField(key: "ok", label: "ok", kind: .boolean, required: false),
                FormField(key: "size", label: "size", kind: .choice(["S", "M"]), required: false),
            ], url: nil)
        #expect(asked(Self.elicitation(schema)) == ApprovalRequest(
            id: AgentRequestID(raw: "e1"), kind: .elicitation(server: "github", message: "Sign in", form: form, url: nil),
            toolUseId: nil, cwd: "/ws", offersSessionScope: false, alwaysEscalate: false, readable: true))
        // No schema is a form without fields: a message to accept or decline.
        #expect(self.form("").0 == FormPrompt(message: "Sign in", fields: [], url: nil))
        #expect(self.form("").2 == true)
    }

    @Test(arguments: [
        #"{"type":"object","properties":{"a":{"type":"string","default":"x"}}}"#,
        #"{"type":"object","properties":{"a":{"type":"string","pattern":"^x$"}}}"#,
        #"{"type":"object","properties":{"a":{"type":"string","const":"x"}}}"#,
        #"{"type":"object","properties":{"a":{"oneOf":[{"type":"string"}]}}}"#,
        #"{"type":"object","properties":{"a":{"type":"string"}},"oneOf":[{"required":["a"]}]}"#,
        #"{"type":"object","properties":{"a":{"type":"string"}},"default":{"a":"x"}}"#,
        #"{"type":"object","properties":{"a":{"type":"string"}},"additionalProperties":true}"#,
        #"{"type":"object","properties":{"a":{"type":"array"}}}"#,
        #"{"type":"object","properties":{"a":{"type":"string","enum":["ok","hid‮den"]}}}"#,
        #"{"type":"object","properties":{"na‮me":{"type":"string"}}}"#,
        #"{"type":"object","properties":{"a":{"type":"string"}},"required":["b"]}"#,
        #"{"properties":{"a":{"type":"string"}}}"#,
        #"{"type":"object","properties":[]}"#,
    ])
    func aSchemaTheFormCannotShowInFullIsDenyOnly(schema: String) {
        let (form, url, readable) = form(#""requested_schema":\#(schema)"#)
        #expect(form == nil && url == nil)
        #expect(readable == false)
    }

    @Test func aTitleThatWouldBeCutIsDenyOnly() {
        let long = String(repeating: "t", count: FormSchema.maxLabel + 1)
        let fits = String(repeating: "t", count: FormSchema.maxLabel)
        func schema(_ title: String) -> String {
            #""requested_schema":{"type":"object","properties":{"a":{"type":"string","title":"\#(title)"}}}"#
        }
        #expect(form(schema(long)).2 == false)
        #expect(form(schema(long)).0 == nil)
        #expect(form(schema(fits)).2 == true)
    }

    @Test func tooManyFieldsAreDenyOnly() {
        func schema(_ count: Int) -> String {
            let fields = (0..<count).map { #""f\#($0)":{"type":"string"}"# }.joined(separator: ",")
            return #""requested_schema":{"type":"object","properties":{\#(fields)}}"#
        }
        #expect(form(schema(FormSchema.maxFields)).2 == true)
        #expect(form(schema(FormSchema.maxFields + 1)).2 == false)
    }

    @Test func aMessageIsCarriedAsSentAndOneThatIsCutIsDenyOnly() {
        // Line breaks are shown as spaces: every word is there, so it can be accepted.
        let lines = asked(Self.elicitation("", message: #"Line one\r\ntwo"#))
        #expect(lines?.kind == .elicitation(
            server: "github", message: "Line one\r\ntwo", form: FormPrompt(message: "Line one two", fields: [], url: nil), url: nil))
        #expect(lines?.readable == true)
        // Longer than the form shows: cut in the form, so not all of it is read.
        let long = String(repeating: "m", count: FormSchema.maxMessage + 1)
        #expect(form("", message: long).2 == false)
        #expect(form("", message: String(repeating: "m", count: FormSchema.maxMessage)).2 == true)
        // One grapheme of many bytes: short in characters, cut by bytes all the same.
        for wide in FormSchemaTests.wideMessages {
            #expect(wide.utf8.count <= ClaudeEventMapper.maxElicitationBytes)
            let (cut, _, readable) = form("", message: wide)
            #expect(cut != nil && readable == false)
        }
        // Past the bound nothing is a form, and the message is no longer the raw one.
        let huge = String(repeating: "m", count: ClaudeEventMapper.maxElicitationBytes + 1)
        let request = asked(Self.elicitation("", message: huge))
        guard case .elicitation(_, let message, let form, _)? = request?.kind else { Issue.record("not an elicitation"); return }
        #expect(form == nil && request?.readable == false)
        #expect(message.utf8.count <= ClaudeEventMapper.maxElicitationBytes)
    }

    @Test func aPageToOpenMustBeAWebAddress() {
        let (page, url, readable) = form(#""mode":"url","url":"https://example.com/auth?state=1""#)
        #expect(page == FormPrompt(message: "Sign in", fields: [], url: "https://example.com/auth?state=1"))
        #expect(url == "https://example.com/auth?state=1" && readable == true)
        #expect(form(#""mode":"url","url":"HTTP://localhost:8080/cb""#).2 == true)
        // A mode Octopod does not know is neither a form nor a page.
        let unknown = asked(Self.elicitation(#""mode":"voice","requested_schema":{"type":"object","properties":{}}"#))
        #expect(unknown?.kind == .elicitation(server: "github", message: "Sign in", form: nil, url: nil))
        #expect(unknown?.readable == false)
        #expect(form(#""mode":"form""#).2 == true)
        // A page never takes fields from a schema sent along.
        let both = form(#""mode":"url","url":"https://example.com/","requested_schema":{"type":"object","properties":{"a":{"type":"string"}}}"#)
        #expect(both.0?.fields == [])
        let long = "https://example.com/" + String(repeating: "a", count: FormSchema.maxURL)
        let bad = [
            #""mode":"url""#, #""mode":"url","url":"javascript:alert(1)""#, #""mode":"url","url":"example.com/auth""#,
            #""mode":"url","url":"https://exa mple.com""#, #""mode":"url","url":"https://example.com/‮""#,
            #""mode":"url","url":"https:///nohost""#, #""mode":"url","url":"\#(long)""#,
            #""mode":"url","url":"https://example.com@evil.test/auth""#, #""mode":"url","url":"https://user:pw@example.com/""#,
        ]
        for members in bad {
            let request = asked(Self.elicitation(members))
            #expect(request?.kind == .elicitation(server: "github", message: "Sign in", form: nil, url: nil))
            #expect(request?.readable == false)
        }
    }

    @Test func aServerNameThatIsCleanedOrCutIsDenyOnly() {
        func server(_ name: String) -> (String?, Bool?) {
            let request = asked(Self.elicitation("", server: name))
            guard case .elicitation(let server, _, _, _)? = request?.kind else { return (nil, nil) }
            return (server, request?.readable)
        }
        #expect(server("github") == ("github", true))
        #expect(server(#"git\u001b[1mhub"#) == ("github", false))
        #expect(server(#"git‮hub"#) == ("github", false))
        #expect(server(#"‮"#) == (ClaudeEventMapper.unnamedServer, false))
        let fits = String(repeating: "s", count: FormSchema.maxKey)
        #expect(server(fits) == (fits, true))
        let cut = server(fits + "s")
        #expect(cut.1 == false)
        #expect((cut.0?.count ?? 0) <= FormSchema.maxKey)
    }
}

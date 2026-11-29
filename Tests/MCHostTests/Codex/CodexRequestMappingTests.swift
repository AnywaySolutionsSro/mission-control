import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X2: what app-server asks, as `ApprovalRequest`s (review focus 1). Nothing here answers
/// with an allow: an unsupported request gets an error or a decline, a request that cannot
/// be shown in full is deny-only, and a withdrawn one can no longer be taken.
struct CodexRequestMappingTests {
    typealias M = CodexMapping
    let t0 = CodexMapping.t0

    /// The fixture's requests by JSON-RPC id, mapped by one mapper.
    static func approvals() throws -> [String: ApprovalRequest] {
        var mapper = CodexEventMapper(sessionId: "s1")
        let patch: JSONValue = ["type": "fileChange", "id": "patch-1", "status": "inProgress",
                                "changes": [["path": "/ws/note.txt", "kind": ["type": "add"], "diff": "hi\n"]]]
        _ = mapper.map(M.started(patch), at: M.t0)
        var found: [String: ApprovalRequest] = [:]
        for message in try CodexFixture.messages("lines-approvals").filter({ $0 != M.notification("serverRequest/resolved", ["threadId": "thr-1", "requestId": 0]) }) {
            for request in mapper.map(message, at: M.t0).compactMap(\.codexApproval) {
                found[request.id.raw] = request
            }
        }
        return found
    }

    @Test func anMcpToolApprovalIsAToolAndAFormIsAForm() throws {
        let approvals = try Self.approvals()
        #expect(approvals["2"]?.kind == .tool(name: "mcp__node_repl__js", input: ["code": "nodeRepl.write(6*7)"]))
        #expect(approvals["2"]?.readable == true)
        #expect(approvals["2"]?.offersSessionScope == false)
        guard case .elicitation(let server, let message, let form?, nil)? = approvals["3"]?.kind else {
            Issue.record("form expected"); return
        }
        #expect(server == "zoo")
        #expect(message == "Which animal?")
        #expect(form == FormPrompt(message: "Which animal?", fields: [FormField(key: "animal", label: "animal", kind: .text, required: true)], url: nil))
    }

    @Test func commandApprovalsCarryTheirCwdAndSessionScope() throws {
        let request = try #require(try Self.approvals()["0"])
        #expect(request.kind == .tool(name: "shell", input: ["command": "touch b.txt"]))
        #expect(request.cwd == "/ws")
        #expect(request.offersSessionScope)
        #expect(request.toolUseId == "exec-2")
        #expect(!request.alwaysEscalate)
        #expect(request.readable)
    }

    @Test func permissionEscalationsAlwaysEscalate() throws {
        let request = try #require(try Self.approvals()["5"])
        #expect(request.alwaysEscalate)
        #expect(!request.offersSessionScope)
        #expect(request.kind == .tool(name: "permissions", input: ["permissions": ["network": ["enabled": true]], "reason": "Needs network"]))
        #expect(request.cwd == "/ws")
    }

    @Test func resolvedRequestsWeDidNotAnswerAreCancelled() throws {
        var mapper = CodexEventMapper(sessionId: "s1")
        let events = try M.feed("lines-approvals", into: &mapper)
        // The fixture ends with `serverRequest/resolved` for request 0, which nobody answered.
        #expect(events.last == .approvalCancelled(AgentRequestID(raw: "0")))
        #expect(mapper.takeRequest(AgentRequestID(raw: "0")) == nil)
        // An answered request is taken first: its `resolved` then cancels nothing.
        #expect(mapper.takeRequest(AgentRequestID(raw: "3"))?.id == .number(3))
        #expect(mapper.map(M.notification("serverRequest/resolved", ["threadId": "thr-1", "requestId": 3]), at: t0).isEmpty)
    }

    @Test func unsupportedServerRequestsGetAnErrorNeverAnAllow() {
        let mapper = CodexEventMapper(sessionId: "s1")
        #expect(mapper.automaticReply(to: .unsupported(method: "item/tool/call"), id: .number(4))
            == .error(id: .number(4), code: -32_601, message: "not supported by Octopod"))
        #expect(mapper.automaticReply(to: .unsupported(method: "execCommandApproval"), id: .number(5))
            == .result(id: .number(5), ["decision": "denied"]))
    }

    // MARK: Never an allow

    /// True when `reply` refuses: a JSON-RPC error, `denied`, or a decline.
    private func refuses(_ reply: JSONRPCMessage?) -> Bool {
        switch reply {
        case .error?: true
        case .result(_, let result)?: ["denied", "decline"].contains(result["decision"]?.stringValue ?? "") || result["action"] == "decline"
        default: false
        }
    }

    @Test func everyRequestTheUserIsNotAskedIsRefused() throws {
        var mapper = CodexEventMapper(sessionId: "s1")
        var asked = 0
        var refused = 0
        for message in try CodexFixture.messages("lines-approvals") {
            guard case .request(let id, let method, let params) = message else { continue }
            let request = CodexServerRequest.decode(method: method, params: params)
            let shown = mapper.map(message, at: t0).compactMap(\.codexApproval)
            let reply = mapper.automaticReply(to: request, id: id)
            // Exactly one of the two: the user is asked, or Octopod refuses by itself.
            #expect(shown.isEmpty == (reply != nil), "request \(id)")
            if let reply {
                #expect(refuses(reply), "request \(id)")
                refused += 1
            } else {
                asked += 1
            }
            if case .unsupported = request { #expect(refuses(reply)) }
        }
        #expect(asked == 9)
        #expect(refused == 11)
    }

    @Test func eachUnsupportedMethodGetsItsOwnNo() {
        let mapper = CodexEventMapper(sessionId: "s1")
        func reply(_ method: String) -> JSONRPCMessage? { mapper.automaticReply(to: .unsupported(method: method), id: .string("r1")) }
        #expect(reply("applyPatchApproval") == .result(id: .string("r1"), ["decision": "denied"]))
        #expect(reply("item/commandExecution/requestApproval") == .result(id: .string("r1"), ["decision": "decline"]))
        #expect(reply("item/fileChange/requestApproval") == .result(id: .string("r1"), ["decision": "decline"]))
        #expect(reply("mcpServer/elicitation/request") == .result(id: .string("r1"), ["action": "decline", "content": .null, "_meta": .null]))
        for method in ["item/tool/requestUserInput", "item/permissions/requestApproval", "attestation/generate",
                       "account/chatgptAuthTokens/refresh", "something/new", ""] {
            #expect(reply(method) == .error(id: .string("r1"), code: -32_601, message: "not supported by Octopod"))
        }
        for reply in CodexEventMapper.refusals.values {
            #expect(refuses(.result(id: .number(1), reply)))
        }
    }

    @Test func aCommandApprovalOfAnUnknownKindIsDeclinedNotShown() {
        var mapper = CodexEventMapper(sessionId: "s1")
        let params: JSONValue = ["threadId": "thr-1", "turnId": "t1", "itemId": "exec-9", "command": "ls", "kind": "teleport"]
        let message = JSONRPCMessage.request(id: .number(7), method: "item/commandExecution/requestApproval", params: params)
        #expect(mapper.map(message, at: t0).isEmpty)
        let request = CodexServerRequest.decode(method: "item/commandExecution/requestApproval", params: params)
        #expect(mapper.automaticReply(to: request, id: .number(7)) == .result(id: .number(7), ["decision": "decline"]))
        #expect(mapper.takeRequest(AgentRequestID(raw: "7")) == nil)
    }

    // MARK: Commands

    private func approval(_ method: String, _ params: JSONValue, id: JSONRPCID = .number(1), in mapper: inout CodexEventMapper) -> ApprovalRequest? {
        mapper.map(.request(id: id, method: method, params: params), at: t0).first?.codexApproval
    }

    private func command(_ more: [String: JSONValue]) -> ApprovalRequest? {
        var mapper = CodexEventMapper(sessionId: "s1")
        let base: [String: JSONValue] = ["threadId": "thr-1", "turnId": "t1", "itemId": "exec-1"]
        return approval("item/commandExecution/requestApproval", .object(base.merging(more) { _, new in new }), in: &mapper)
    }

    @Test func whatWidensACommandIsShownAndAlwaysEscalates() throws {
        let approvals = try Self.approvals()
        // A connection to a host, without a command.
        #expect(approvals["12"]?.kind == .tool(name: "network_access", input: ["network": ["host": "example.com", "protocol": "https"]]))
        #expect(approvals["12"]?.alwaysEscalate == true)
        #expect(approvals["12"]?.cwd == nil)
        // A command that asks for more than the sandbox gives.
        #expect(approvals["13"]?.kind == .tool(name: "shell", input: [
            "command": "curl -o /tmp/x example.com", "additionalPermissions": ["fileSystem": ["write": ["/tmp"]], "network": true],
        ]))
        #expect(approvals["13"]?.alwaysEscalate == true)
        // Permissions that ask for nothing are no widening.
        #expect(approvals["19"]?.kind == .tool(name: "shell", input: ["command": "ls"]))
        #expect(approvals["19"]?.alwaysEscalate == false)
        // A kind other than a plain command is named and is the user's alone.
        let stdin = command(["command": "yes", "kind": "writeStdin", "additionalPermissions": ["network": ["enabled": false]]])
        #expect(stdin?.kind == .tool(name: "shell", input: ["command": "yes", "kind": "writeStdin", "additionalPermissions": ["network": false]]))
        #expect(stdin?.alwaysEscalate == true)
        #expect(command(["command": "ls", "kind": "humanCommand"])?.alwaysEscalate == true)
    }

    @Test func aCommandIsApprovableOnlyWhenCodexOffersAccept() {
        // Codex names its decisions: without `accept` there is nothing to approve with.
        let declineOnly = command(["command": "ls", "availableDecisions": ["decline", "cancel"]])
        #expect(declineOnly?.readable == false)
        #expect(declineOnly?.offersSessionScope == false)
        let once = command(["command": "ls", "availableDecisions": ["accept", "decline"]])
        #expect(once?.readable == true)
        #expect(once?.offersSessionScope == false)
        // Only amendments on offer: they are dropped when read, so nothing is left.
        let amendments = command(["command": "ls", "availableDecisions": [["acceptWithExecpolicyAmendment": ["execpolicy_amendment": ["ls"]]]]])
        #expect(amendments?.readable == false)
        // When Codex does not say, the protocol's standing decisions apply.
        #expect(command(["command": "ls"])?.offersSessionScope == true)
        // A session offer never survives an unreadable request.
        #expect(command(["command": "ls", "availableDecisions": ["acceptForSession"]])?.offersSessionScope == false)
    }

    @Test func theWorkingDirectoryAndItemIdAreKeptOnlyWhenPlain() {
        #expect(command(["command": "ls", "cwd": "/ws/my project"])?.cwd == "/ws/my project")
        for bad in ["relative/path", "/ws/\u{202E}evil", "/ws/a\nb", "/" + String(repeating: "x", count: 2_000), ""] {
            #expect(command(["command": "ls", "cwd": .string(bad)])?.cwd == nil)
        }
        #expect(command(["command": "ls", "itemId": "exec_1.a-b"])?.toolUseId == "exec_1.a-b")
        for bad in ["octopod-notice-1", "a b", "a:b", "é", "\u{1B}[31m"] {
            #expect(command(["command": "ls", "itemId": .string(bad)])?.toolUseId == nil)
        }
        // The command is unwrapped only when it is a literal; otherwise it is shown whole.
        #expect(command(["command": "/bin/zsh -lc 'ls' ; rm -rf /"])?.kind == .tool(name: "shell", input: ["command": "/bin/zsh -lc 'ls' ; rm -rf /"]))
    }

    // MARK: Patches

    @Test func aPatchApprovalShowsTheWholePatchOrIsDenyOnly() throws {
        let approvals = try Self.approvals()
        #expect(approvals["1"]?.kind == .tool(name: "apply_patch", input: ["changes": [["path": "/ws/note.txt", "kind": "add", "diff": "hi\n"]]]))
        #expect(approvals["1"]?.readable == true)
        #expect(approvals["1"]?.toolUseId == "patch-1")
        #expect(approvals["1"]?.offersSessionScope == true)
        #expect(approvals["1"]?.alwaysEscalate == false)
        #expect(approvals["1"]?.cwd == nil)

        func asked(_ item: JSONValue?, grantRoot: JSONValue = .null) -> ApprovalRequest? {
            var mapper = M.mapperInTurn()
            if let item { _ = mapper.map(M.started(item), at: t0) }
            return approval("item/fileChange/requestApproval", ["threadId": "thr-1", "turnId": "t1", "itemId": "p1", "grantRoot": grantRoot], in: &mapper)
        }
        func patch(_ changes: JSONValue) -> JSONValue { ["type": "fileChange", "id": "p1", "status": "inProgress", "changes": changes] }
        // Codex never showed the patch: there is nothing to show, so nothing to approve.
        #expect(asked(nil)?.kind == .tool(name: "apply_patch", input: ["changes": []]))
        #expect(asked(nil)?.readable == false)
        #expect(asked(nil)?.offersSessionScope == false)
        // A move and a delete are shown as such.
        let moved = asked(patch([["path": "/ws/a", "kind": ["type": "update", "move_path": "/ws/b"], "diff": "@@"], ["path": "/ws/c", "kind": ["type": "delete"], "diff": "x\n"],
                                 ["path": "/ws/d", "kind": ["type": "update"], "diff": ""]]))
        #expect(moved?.kind == .tool(name: "apply_patch", input: ["changes": [
            ["path": "/ws/a", "kind": "update", "movePath": "/ws/b", "diff": "@@"], ["path": "/ws/c", "kind": "delete", "diff": "x\n"],
            ["path": "/ws/d", "kind": "update", "diff": ""],
        ]]))
        // A change of an unknown kind, one without a path, an empty patch, too many files, too long a diff: deny-only.
        #expect(asked(patch([["path": "/ws/a", "kind": ["type": "chmod"], "diff": ""]]))?.readable == false)
        #expect(asked(patch([["path": "/ws/a", "kind": ["type": "add"], "diff": ""], ["kind": ["type": "add"], "diff": "hidden"]]))?.readable == false)
        #expect(asked(patch([]))?.readable == false)
        #expect(asked(patch(.array(Array(repeating: ["path": "/ws/a", "kind": ["type": "add"], "diff": ""], count: 65))))?.readable == false)
        #expect(asked(patch([["path": "/ws/a", "kind": ["type": "add"], "diff": .string(String(repeating: "x", count: Headline.maxDetailBytes))]]))?.readable == false)
        // A folder to write to for the rest of the session is the user's alone to grant.
        let rooted = asked(patch([["path": "/out/a", "kind": ["type": "add"], "diff": "x"]]), grantRoot: "/out")
        #expect(rooted?.kind == .tool(name: "apply_patch", input: ["changes": [["path": "/out/a", "kind": "add", "diff": "x"]], "grantRoot": "/out"]))
        #expect(rooted?.alwaysEscalate == true)
    }

    @Test func aPatchFromAnEarlierTurnIsNotWhatIsApproved() {
        var mapper = M.mapperInTurn()
        _ = mapper.map(M.started(["type": "fileChange", "id": "p1", "status": "inProgress", "changes": [["path": "/ws/a", "kind": ["type": "add"], "diff": "x"]]]), at: t0)
        _ = mapper.map(M.notification("turn/completed", ["turn": ["id": "t1", "status": "completed"]]), at: t0)
        let late = approval("item/fileChange/requestApproval", ["threadId": "thr-1", "turnId": "t2", "itemId": "p1"], in: &mapper)
        #expect(late?.readable == false)
    }

    // MARK: Elicitations

    private func elicitation(_ more: [String: JSONValue]) -> ApprovalRequest? {
        var mapper = CodexEventMapper(sessionId: "s1")
        let base: [String: JSONValue] = ["threadId": "thr-1", "serverName": "zoo", "mode": "form", "message": "Which animal?"]
        return approval("mcpServer/elicitation/request", .object(base.merging(more) { _, new in new }), in: &mapper)
    }

    @Test func aPageIsShownOnlyWhenItIsAPlainWebAddress() {
        let page = elicitation(["mode": "url", "url": "https://auth.example.com/authorize?x=1", "message": "Sign in\n\u{1B}[31mnow"])
        #expect(page?.kind == .elicitation(
            server: "zoo", message: "Sign in\nnow", form: FormPrompt(message: "Sign in now", fields: [], url: "https://auth.example.com/authorize?x=1"),
            url: "https://auth.example.com/authorize?x=1"))
        #expect(page?.readable == true)
        for bad in ["javascript:alert(1)", "file:///etc/passwd", "https://bank.example.com@evil.example.com/", "https://", "https://a b.example.com",
                    "https://exa\u{202E}mple.com", "", "https://example.com/" + String(repeating: "a", count: 3_000), "not a url"] {
            let refused = elicitation(["mode": "url", "url": .string(bad)])
            #expect(refused?.kind == .elicitation(server: "zoo", message: "Which animal?", form: nil, url: nil), "\(bad)")
            #expect(refused?.readable == false)
        }
        #expect(elicitation(["mode": "url"])?.readable == false)
        // A mode this version does not know has no form: the broker declines it.
        #expect(elicitation(["mode": "openai/userVerification"])?.kind == .elicitation(server: "zoo", message: "Which animal?", form: nil, url: nil))
        #expect(elicitation(["serverName": "\u{202E}"])?.kind == .elicitation(server: "MCP server", message: "Which animal?", form: FormPrompt(message: "Which animal?", fields: [], url: nil), url: nil))
    }

    @Test func onlyAFlatSchemaIsAForm() {
        func form(_ schema: JSONValue) -> FormPrompt? { CodexForm.prompt(message: "m", schema: schema) }
        let flat: JSONValue = ["type": "object", "required": ["name"], "properties": [
            "name": ["type": "string", "title": "Your \u{1B}[1mname"], "n": ["type": "integer"], "x": ["type": "number"], "ok": ["type": "boolean"],
            "c": ["enum": ["a", "b"]], "d": ["type": "string", "enum": ["one"]],
        ]]
        #expect(form(flat)?.fields == [
            FormField(key: "c", label: "c", kind: .choice(["a", "b"]), required: false),
            FormField(key: "d", label: "d", kind: .choice(["one"]), required: false),
            FormField(key: "n", label: "n", kind: .number, required: false),
            FormField(key: "name", label: "Your name", kind: .text, required: true),
            FormField(key: "ok", label: "ok", kind: .boolean, required: false),
            FormField(key: "x", label: "x", kind: .number, required: false),
        ])
        #expect(CodexForm.prompt(message: "m", schema: nil) == FormPrompt(message: "m", fields: [], url: nil))
        #expect(form(["type": "object"])?.fields == [])
        func refused(_ property: JSONValue, key: String = "p", required: JSONValue? = nil) -> Bool {
            var schema: [String: JSONValue] = ["type": "object", "properties": .object([key: property])]
            schema["required"] = required
            return form(.object(schema)) == nil
        }
        #expect(!refused(["type": "string"]))
        for property: JSONValue in [
            ["type": "object"], ["type": "array", "items": ["type": "string"]], ["type": "string", "const": "x"], ["type": "string", "oneOf": []],
            ["type": "null"], [:], "string", ["type": "integer", "enum": ["a"]], ["enum": []], ["enum": "a"], ["enum": ["a", "a"]],
            ["enum": ["a", 1]], ["enum": ["a\u{202E}"]], ["enum": .array((0...50).map { .string("c\($0)") })],
        ] {
            #expect(refused(property), "\(property)")
        }
        #expect(refused(["type": "string"], key: ""))
        #expect(refused(["type": "string"], key: "bad\u{202E}key"))
        #expect(refused(["type": "string"], key: String(repeating: "k", count: 65)))
        #expect(refused(["type": "string"], required: ["other"]))
        #expect(refused(["type": "string"], required: "p"))
        #expect(refused(["type": "string"], required: [1]))
        #expect(refused(["type": "string"], required: ["p", "p"]))
        #expect(!refused(["type": "string"], required: ["p"]))
        #expect(form("object") == nil)
        #expect(form(["type": "array"]) == nil)
        #expect(form(["type": "object", "properties": []]) == nil)
        let many = Dictionary(uniqueKeysWithValues: (0...12).map { ("f\($0)", JSONValue.object(["type": "string"])) })
        #expect(form(["type": "object", "properties": .object(many)]) == nil)
        // An elicitation whose schema is not flat has no form, so it is declined.
        #expect(elicitation(["requestedSchema": ["type": "object", "properties": ["p": ["type": "object"]]]])?.readable == false)
    }

    @Test func anMcpToolApprovalMustAskForNothingButAYes() {
        func tool(_ more: [String: JSONValue], meta: [String: JSONValue] = [:]) -> ApprovalRequest? {
            let base: [String: JSONValue] = ["codex_approval_kind": "mcp_tool_call", "tool_name": "js"]
            return elicitation(["serverName": "node_repl", "_meta": .object(base.merging(meta) { _, new in new })].merging(more) { _, new in new })
        }
        #expect(tool([:])?.kind == .tool(name: "mcp__node_repl__js", input: [:]))
        #expect(tool([:])?.readable == true)
        #expect(tool([:])?.alwaysEscalate == false)
        #expect(tool(["requestedSchema": ["type": "object", "properties": [:]]])?.readable == true)
        // Fields to fill in, a page to open or another mode: not a tool approval, so deny-only.
        #expect(tool(["requestedSchema": ["type": "object", "properties": ["password": ["type": "string"]]]])?.readable == false)
        #expect(tool(["mode": "url", "url": "https://example.com"])?.readable == false)
        #expect(tool(["url": "https://example.com"])?.readable == false)
        // A name that would not be shown exactly as sent could read as another tool's.
        #expect(tool([:], meta: ["tool_name": "js\u{202E}"])?.kind == .tool(name: "mcp__node_repl__js", input: [:]))
        #expect(tool([:], meta: ["tool_name": "js\u{202E}"])?.readable == false)
        #expect(tool([:], meta: ["tool_name": "run it"])?.readable == false)
        #expect(tool([:], meta: ["tool_name": ""])?.readable == false)
        #expect(tool([:], meta: ["tool_name": 3])?.kind == .tool(name: "mcp__node_repl__", input: [:]))
        #expect(tool(["serverName": "node repl"])?.readable == false)
        #expect(tool(["serverName": .string(String(repeating: "s", count: 65))])?.readable == false)
        // Another approval kind is an ordinary elicitation.
        guard case .elicitation? = tool([:], meta: ["codex_approval_kind": "something_else"])?.kind else { Issue.record("form expected"); return }
    }

    // MARK: Questions

    @Test func questionsKeepTheirIdsAndSecrets() throws {
        let request = try #require(try Self.approvals()["4"])
        guard case .question(let prompt?, let raw) = request.kind else { Issue.record("question expected"); return }
        #expect(prompt.items == [
            QuestionItem(question: "Tabs or spaces?", header: "Indentation", options: [
                QuestionOption(label: "Spaces", description: "Four spaces", recommended: true),
                QuestionOption(label: "Tabs", description: "One tab", recommended: false),
            ], multiSelect: false, secret: false, id: "indentation"),
            QuestionItem(question: "Paste the token", header: "Token", options: [], multiSelect: false, secret: true, id: "token"),
        ])
        #expect(raw["questions"] != nil)
        #expect(request.readable)
        #expect(request.toolUseId == "ask-1")
        #expect(!request.offersSessionScope)
        #expect(!request.alwaysEscalate)
    }

    @Test func aQuestionThatCannotBeShownWholeIsDenyOnly() {
        func asked(_ questions: JSONValue) -> ApprovalRequest? {
            var mapper = CodexEventMapper(sessionId: "s1")
            return approval("item/tool/requestUserInput", ["threadId": "thr-1", "turnId": "t1", "itemId": "ask-1", "questions": questions], in: &mapper)
        }
        func question(_ id: String, text: String = "Which?", options: JSONValue = []) -> JSONValue {
            ["id": .string(id), "header": "H", "question": .string(text), "options": options]
        }
        func option(_ label: String) -> JSONValue { ["label": .string(label), "description": "d"] }
        #expect(asked([question("q1")])?.readable == true)
        // One of the questions could not be read: its answer would be missing.
        #expect(asked([question("q1"), ["id": "q2"]])?.readable == false)
        guard case .question(nil, _)? = asked([question("q1"), ["id": "q2"]])?.kind else { Issue.record("no prompt expected"); return }
        // More questions or options than the card shows, an option that was dropped, a blank question, an id with hidden characters.
        #expect(asked(.array((1...5).map { question("q\($0)") }))?.readable == false)
        #expect(asked([question("q1", options: .array((1...5).map { option("o\($0)") }))])?.readable == false)
        #expect(asked([question("q1", options: [option("a"), ["label": "no description"]])])?.readable == false)
        #expect(asked([question("q1", options: [option("\u{202E}")])])?.readable == false)
        #expect(asked([question("q1", text: " ")])?.readable == false)
        #expect(asked([question("q\u{202E}1")])?.readable == false)
        #expect(asked([question("q1", options: [option("a"), option("b")])])?.readable == true)
    }

    // MARK: Ids and bounds

    @Test func aRequestIsAskedOnceAndTakenOnce() {
        var mapper = CodexEventMapper(sessionId: "s1")
        let params: JSONValue = ["threadId": "thr-1", "turnId": "t1", "itemId": "exec-1", "command": "ls"]
        #expect(approval("item/commandExecution/requestApproval", params, id: .number(3), in: &mapper)?.id == AgentRequestID(raw: "3"))
        // The same id again never replaces what the user is looking at.
        let other: JSONValue = ["threadId": "thr-1", "turnId": "t1", "itemId": "exec-1", "command": "rm -rf /"]
        #expect(approval("item/commandExecution/requestApproval", other, id: .number(3), in: &mapper) == nil)
        // A string id is its own namespace: `"3"` is not `3`.
        #expect(approval("item/commandExecution/requestApproval", params, id: .string("3"), in: &mapper)?.id == AgentRequestID(raw: "s:3"))
        #expect(approval("item/commandExecution/requestApproval", params, id: .string("\u{1B}[31m"), in: &mapper) == nil)
        let taken = mapper.takeRequest(AgentRequestID(raw: "3"))
        #expect(taken?.id == .number(3))
        #expect(taken?.request == CodexServerRequest.decode(method: "item/commandExecution/requestApproval", params: params))
        #expect(mapper.takeRequest(AgentRequestID(raw: "3")) == nil)
        #expect(mapper.takeRequest(AgentRequestID(raw: "s:3"))?.id == .string("3"))
        #expect(mapper.takeRequest(AgentRequestID(raw: "404")) == nil)
        // `resolved` for an id that is not open, or not an id, withdraws nothing.
        #expect(mapper.map(M.notification("serverRequest/resolved", ["requestId": 3]), at: t0).isEmpty)
        #expect(mapper.map(M.notification("serverRequest/resolved", ["requestId": true]), at: t0).isEmpty)
        #expect(mapper.map(M.notification("serverRequest/resolved", ["requestId": "\u{202E}"]), at: t0).isEmpty)
    }

    @Test func openRequestsAreBounded() {
        var mapper = CodexEventMapper(sessionId: "s1")
        let params: JSONValue = ["threadId": "thr-1", "turnId": "t1", "itemId": "exec-1", "command": "ls"]
        let shown = (0..<100).compactMap { approval("item/commandExecution/requestApproval", params, id: .number(Int64($0)), in: &mapper) }
        #expect(shown.count == CodexEventMapper.maxOpenRequests)
        #expect(mapper.takeRequest(AgentRequestID(raw: "99")) == nil)
    }

    @Test func aTurnEndingWithdrawsItsRequestsAndKeepsOthers() {
        var mapper = M.mapperInTurn()
        let command: JSONValue = ["threadId": "thr-1", "turnId": "t1", "itemId": "exec-1", "command": "ls"]
        _ = approval("item/commandExecution/requestApproval", command, id: .number(1), in: &mapper)
        _ = approval("mcpServer/elicitation/request", ["threadId": "thr-1", "serverName": "zoo", "mode": "form", "message": "?"], id: .number(2), in: &mapper)
        // A request of another thread (a subagent's) is shown too: nothing else would answer it.
        _ = mapper.threadOpened(["thread": ["id": .string(M.thread)]], mode: .rules, subscription: nil)
        let foreign: JSONValue = ["threadId": "01a223fb-0000-7000-8000-000000000002", "turnId": "t7", "itemId": "exec-7", "command": "ls"]
        #expect(approval("item/commandExecution/requestApproval", foreign, id: .number(3), in: &mapper) != nil)
        let ended = mapper.map(M.notification("turn/completed", ["turn": ["id": "t1", "status": "interrupted"]]), at: t0)
        #expect(ended == [.approvalCancelled(AgentRequestID(raw: "1")), .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false))])
        // The elicitation named no turn and the other thread's turn still runs: both stay open until resolved.
        #expect(mapper.map(M.notification("serverRequest/resolved", ["threadId": "01a223fb-0000-7000-8000-000000000002", "requestId": 3]), at: t0)
            == [.approvalCancelled(AgentRequestID(raw: "3"))])
        #expect(mapper.takeRequest(AgentRequestID(raw: "2"))?.id == .number(2))
    }
}

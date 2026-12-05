import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X2: what app-server asks, as `ApprovalRequest`s (review focus 1). Nothing here answers
/// with an allow: a request that is not shown is refused at once, a request that cannot be
/// shown in full is deny-only, and what the card shows is what would be approved.
struct CodexRequestMappingTests {
    typealias M = CodexMapping
    let t0 = CodexMapping.t0
    static let otherThread = "01a223fb-0000-7000-8000-000000000002"

    /// The fixture's requests by JSON-RPC id, mapped by one mapper.
    static func approvals() throws -> [String: ApprovalRequest] {
        var mapper = CodexEventMapper(sessionId: "s1")
        var found: [String: ApprovalRequest] = [:]
        for message in try CodexFixture.messages("lines-approvals") {
            for request in mapper.map(message, at: M.t0).compactMap(\.codexApproval) {
                found[request.id.raw] = request
            }
        }
        return found
    }

    /// A mapper whose thread is `M.thread`, in turn `t1`.
    private func mapperOnThread() -> CodexEventMapper {
        var mapper = CodexEventMapper(sessionId: "s1")
        _ = mapper.threadOpened(["thread": ["id": .string(M.thread)]], mode: .rules, subscription: nil)
        _ = mapper.map(M.notification("turn/started", ["threadId": .string(M.thread), "turn": ["id": "t1"]]), at: t0)
        return mapper
    }

    private func approval(_ method: String, _ params: JSONValue, id: JSONRPCID = .number(1), in mapper: inout CodexEventMapper) -> ApprovalRequest? {
        mapper.map(.request(id: id, method: method, params: params), at: t0).first?.codexApproval
    }

    private func command(_ more: [String: JSONValue]) -> ApprovalRequest? {
        var mapper = CodexEventMapper(sessionId: "s1")
        let base: [String: JSONValue] = ["threadId": "thr-1", "turnId": "t1", "itemId": "exec-1"]
        return approval("item/commandExecution/requestApproval", .object(base.merging(more) { _, new in new }), in: &mapper)
    }

    /// True when `reply` refuses: a JSON-RPC error, `denied`, or a decline.
    private func refuses(_ reply: JSONRPCMessage) -> Bool {
        switch reply {
        case .error: true
        case .result(_, let result): ["denied", "decline"].contains(result["decision"]?.stringValue ?? "") || result["action"] == "decline"
        default: false
        }
    }

    // MARK: The brief's cases

    @Test func anMcpToolApprovalIsAToolAndAFormIsAForm() throws {
        let approvals = try Self.approvals()
        #expect(approvals["2"]?.kind == .tool(name: "mcp__node_repl__js", input: [
            "message": "Allow the node_repl MCP server to run tool \"js\"?", "arguments": ["code": "nodeRepl.write(6*7)"],
        ]))
        #expect(approvals["2"]?.readable == true)
        #expect(approvals["2"]?.offersSessionScope == false)
        guard case .elicitation(let server, let message, let form?, nil)? = approvals["3"]?.kind else {
            Issue.record("form expected"); return
        }
        #expect(server == "zoo")
        #expect(message == "Which animal?")
        #expect(form == FormPrompt(message: "Which animal?", fields: [FormField(key: "animal", label: "animal", kind: .text, required: true)], url: nil))
        #expect(FormSchema.carries(form, message: message, url: nil))
    }

    @Test func commandApprovalsCarryTheirCwdAndSessionScope() throws {
        let request = try #require(try Self.approvals()["0"])
        #expect(request.kind == .tool(name: "shell", input: ["command": "touch b.txt", "cwd": "/ws"]))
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
        #expect(request.kind == .tool(name: "permissions", input: ["permissions": ["network": ["enabled": true]], "reason": "Needs network", "cwd": "/ws"]))
        #expect(request.cwd == "/ws")
        #expect(request.readable)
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

    // MARK: Never an allow, never silence

    @Test func everyRequestIsEitherShownOrRefusedAtOnce() throws {
        var mapper = CodexEventMapper(sessionId: "s1")
        var asked = 0
        var refused = 0
        for message in try CodexFixture.messages("lines-approvals") {
            guard case .request(let id, _, _) = message else { continue }
            let shown = mapper.map(message, at: t0).compactMap(\.codexApproval)
            let replies = mapper.takeReplies()
            // Exactly one of the two: the user is asked, or Octopod refuses by itself.
            #expect(shown.count + replies.count == 1, "request \(id)")
            #expect(replies.allSatisfy(refuses), "request \(id)")
            asked += shown.count
            refused += replies.count
        }
        #expect(asked == 9)
        #expect(refused == 11)
        #expect(mapper.takeReplies().isEmpty)
    }

    @Test func eachRequestHasItsOwnNo() throws {
        let mapper = CodexEventMapper(sessionId: "s1")
        func reply(_ method: String) -> JSONRPCMessage { mapper.automaticReply(to: .unsupported(method: method), id: .string("r1")) }
        #expect(reply("applyPatchApproval") == .result(id: .string("r1"), ["decision": "denied"]))
        #expect(reply("item/commandExecution/requestApproval") == .result(id: .string("r1"), ["decision": "decline"]))
        #expect(reply("item/fileChange/requestApproval") == .result(id: .string("r1"), ["decision": "decline"]))
        #expect(reply("mcpServer/elicitation/request") == .result(id: .string("r1"), ["action": "decline", "content": .null, "_meta": .null]))
        for method in ["item/tool/requestUserInput", "item/permissions/requestApproval", "attestation/generate",
                       "account/chatgptAuthTokens/refresh", "something/new", ""] {
            #expect(reply(method) == .error(id: .string("r1"), code: -32_601, message: "not supported by Octopod"))
        }
        // A request that was read but is not shown is refused the same way as its method.
        for message in try CodexFixture.messages("lines-approvals") {
            guard case .request(let id, let method, let params) = message else { continue }
            let request = CodexServerRequest.decode(method: method, params: params)
            #expect(mapper.automaticReply(to: request, id: id) == mapper.automaticReply(to: .unsupported(method: method), id: id), "\(method)")
            #expect(refuses(mapper.automaticReply(to: request, id: id)))
        }
    }

    @Test func aCommandApprovalOfAnUnknownKindIsDeclinedNotShown() {
        var mapper = CodexEventMapper(sessionId: "s1")
        let params: JSONValue = ["threadId": "thr-1", "turnId": "t1", "itemId": "exec-9", "command": "ls", "kind": "teleport"]
        #expect(mapper.map(.request(id: .number(7), method: "item/commandExecution/requestApproval", params: params), at: t0).isEmpty)
        #expect(mapper.takeReplies() == [.result(id: .number(7), ["decision": "decline"])])
        #expect(mapper.takeRequest(AgentRequestID(raw: "7")) == nil)
    }

    @Test func aRequestThatIsNotShownIsDeclinedNeverLeftWaiting() {
        var mapper = CodexEventMapper(sessionId: "s1")
        let method = "item/commandExecution/requestApproval"
        let params: JSONValue = ["threadId": "thr-1", "turnId": "t1", "itemId": "exec-1", "command": "ls"]
        let declined: JSONValue = ["decision": "decline"]
        #expect(approval(method, params, id: .number(3), in: &mapper)?.id == AgentRequestID(raw: "3"))
        #expect(mapper.takeReplies().isEmpty)
        // The same id again: the reply answers that id, so the request open under it is withdrawn too.
        let other: JSONValue = ["threadId": "thr-1", "turnId": "t1", "itemId": "exec-1", "command": "rm -rf /"]
        #expect(mapper.map(.request(id: .number(3), method: method, params: other), at: t0) == [.approvalCancelled(AgentRequestID(raw: "3"))])
        #expect(mapper.takeReplies() == [.result(id: .number(3), declined)])
        #expect(mapper.takeRequest(AgentRequestID(raw: "3")) == nil)
        // An id that cannot be shown.
        for id in ["\u{1B}[31m", "é", "a b", "octopod-1"] {
            #expect(mapper.map(.request(id: .string(id), method: method, params: params), at: t0).isEmpty)
            #expect(mapper.takeReplies() == [.result(id: .string(id), declined)])
        }
        // The 65th open request.
        let shown = (100..<170).compactMap { approval(method, params, id: .number(Int64($0)), in: &mapper) }
        #expect(shown.count == CodexEventMapper.maxOpenRequests)
        #expect(mapper.takeReplies() == (164..<170).map { .result(id: .number(Int64($0)), declined) })
        #expect(mapper.takeRequest(AgentRequestID(raw: "169")) == nil)
        // A payload too long to keep.
        var roomy = CodexEventMapper(sessionId: "s2")
        let huge: JSONValue = ["threadId": "thr-1", "turnId": "t1", "itemId": "exec-1", "command": .string(String(repeating: "x", count: CodexEventMapper.maxRequestBytes))]
        #expect(approval(method, huge, in: &roomy) == nil)
        #expect(roomy.takeReplies() == [.result(id: .number(1), declined)])
        #expect(roomy.open.isEmpty)
    }

    @Test func refusalsNobodyCollectsAreBounded() {
        var mapper = CodexEventMapper(sessionId: "s1")
        for index in 0..<300 {
            _ = mapper.map(.request(id: .number(Int64(index)), method: "item/tool/call", params: [:]), at: t0)
        }
        let replies = mapper.takeReplies()
        #expect(replies.count == CodexEventMapper.maxQueuedReplies)
        #expect(replies.last == .error(id: .number(299), code: -32_601, message: "not supported by Octopod"))
    }

    // MARK: Commands

    @Test func whatWidensACommandIsShownAndAlwaysEscalates() throws {
        let approvals = try Self.approvals()
        // A connection to a host, without a command.
        #expect(approvals["12"]?.kind == .tool(name: "network_access", input: ["network": ["host": "example.com", "protocol": "https"]]))
        #expect(approvals["12"]?.alwaysEscalate == true)
        #expect(approvals["12"]?.cwd == nil)
        // A command that asks for more than the sandbox gives.
        #expect(approvals["13"]?.kind == .tool(name: "shell", input: [
            "command": "curl -o /tmp/x example.com", "cwd": "/ws", "additionalPermissions": ["fileSystem": ["write": ["/tmp"]], "network": true],
        ]))
        #expect(approvals["13"]?.alwaysEscalate == true)
        // Permissions that ask for nothing are no widening, and neither is a working directory.
        #expect(approvals["19"]?.kind == .tool(name: "shell", input: ["command": "ls"]))
        #expect(approvals["19"]?.alwaysEscalate == false)
        #expect(command(["command": "ls", "cwd": "/ws"])?.alwaysEscalate == false)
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
        #expect(command(["command": "ls", "availableDecisions": ["accept", "acceptForSession"]])?.offersSessionScope == true)
        // Only amendments on offer: they are dropped when read, so nothing is left.
        let amendments = command(["command": "ls", "availableDecisions": [["acceptWithExecpolicyAmendment": ["execpolicy_amendment": ["ls"]]]]])
        #expect(amendments?.readable == false)
        // When Codex does not say, the command can be approved once, never for the session.
        #expect(command(["command": "ls"])?.readable == true)
        #expect(command(["command": "ls"])?.offersSessionScope == false)
        // A session offer never survives an unreadable request.
        #expect(command(["command": "ls", "availableDecisions": ["acceptForSession"]])?.offersSessionScope == false)
    }

    @Test func theWorkingDirectoryIsShownAndMustBePlain() {
        let plain = command(["command": "ls", "cwd": "/ws/my project"])
        #expect(plain?.kind == .tool(name: "shell", input: ["command": "ls", "cwd": "/ws/my project"]))
        #expect(plain?.cwd == "/ws/my project")
        #expect(plain?.readable == true)
        // A directory that cannot be shown exactly as sent: the card still shows what was sent,
        // and the request can only be denied.
        for bad in ["relative/path", "/ws/\u{202E}evil", "/ws/a\nb", "/" + String(repeating: "x", count: 2_000), ""] {
            let request = command(["command": "ls", "cwd": .string(bad), "availableDecisions": ["accept", "acceptForSession"]])
            #expect(request?.kind == .tool(name: "shell", input: ["command": "ls", "cwd": .string(bad)]), "\(bad)")
            #expect(request?.cwd == nil)
            #expect(request?.readable == false)
            #expect(request?.offersSessionScope == false)
            var mapper = CodexEventMapper(sessionId: "s1")
            let permissions = approval("item/permissions/requestApproval", [
                "threadId": "thr-1", "turnId": "t1", "itemId": "perm-1", "cwd": .string(bad), "permissions": ["network": ["enabled": true]],
            ], in: &mapper)
            #expect(permissions?.kind == .tool(name: "permissions", input: ["permissions": ["network": ["enabled": true]], "cwd": .string(bad)]))
            #expect(permissions?.readable == false)
            #expect(permissions?.cwd == nil)
        }
        // A directory that is there but is not text is not "no directory".
        for odd: JSONValue in [42, ["/ws"], ["path": "/ws"], true] {
            #expect(command(["command": "ls", "cwd": odd])?.readable == false, "\(odd)")
            #expect(command(["command": "ls", "cwd": odd])?.cwd == nil)
        }
        #expect(command(["command": "ls", "cwd": .null])?.readable == true)
        #expect(command(["command": "ls", "itemId": "exec_1.a-b"])?.toolUseId == "exec_1.a-b")
        for bad in ["octopod-notice-1", "a b", "a:b", "é", "\u{1B}[31m"] {
            #expect(command(["command": "ls", "itemId": .string(bad)])?.toolUseId == nil)
        }
        // The command is unwrapped only when it is a literal; otherwise it is shown whole.
        #expect(command(["command": "/bin/zsh -lc 'ls' ; rm -rf /"])?.kind == .tool(name: "shell", input: ["command": "/bin/zsh -lc 'ls' ; rm -rf /"]))
    }

    // MARK: Patches

    private func patch(_ changes: JSONValue, id: String = "p1") -> JSONRPCMessage {
        M.notification("item/started", ["threadId": .string(M.thread), "turnId": "t1", "item": [
            "type": "fileChange", "id": .string(id), "status": "inProgress", "changes": changes,
        ]])
    }

    private func patchApproval(
        thread: String = M.thread, turn: String = "t1", item: String = "p1", grantRoot: JSONValue = .null, id: Int64 = 1,
        in mapper: inout CodexEventMapper
    ) -> ApprovalRequest? {
        approval("item/fileChange/requestApproval", [
            "threadId": .string(thread), "turnId": .string(turn), "itemId": .string(item), "grantRoot": grantRoot,
        ], id: .number(id), in: &mapper)
    }

    @Test func aPatchApprovalShowsTheWholePatchOrIsDenyOnly() {
        func asked(_ changes: JSONValue?, grantRoot: JSONValue = .null) -> ApprovalRequest? {
            var mapper = mapperOnThread()
            if let changes { _ = mapper.map(patch(changes), at: t0) }
            return patchApproval(grantRoot: grantRoot, in: &mapper)
        }
        let shown = asked([["path": "/ws/note.txt", "kind": ["type": "add"], "diff": "hi\n"]])
        #expect(shown?.kind == .tool(name: "apply_patch", input: ["changes": [["path": "/ws/note.txt", "kind": "add", "diff": "hi\n"]]]))
        #expect(shown?.readable == true)
        #expect(shown?.toolUseId == "p1")
        // Codex does not say it offers the session for a patch, so it is not offered.
        #expect(shown?.offersSessionScope == false)
        #expect(shown?.alwaysEscalate == false)
        #expect(shown?.cwd == nil)
        // Codex never showed the patch: there is nothing to show, so nothing to approve.
        #expect(asked(nil)?.kind == .tool(name: "apply_patch", input: ["changes": []]))
        #expect(asked(nil)?.readable == false)
        // A move and a delete are shown as such.
        let moved = asked([["path": "/ws/a", "kind": ["type": "update", "move_path": "/ws/b"], "diff": "@@"], ["path": "/ws/c", "kind": ["type": "delete"], "diff": "x\n"],
                           ["path": "/ws/d", "kind": ["type": "update"], "diff": ""]])
        #expect(moved?.kind == .tool(name: "apply_patch", input: ["changes": [
            ["path": "/ws/a", "kind": "update", "movePath": "/ws/b", "diff": "@@"], ["path": "/ws/c", "kind": "delete", "diff": "x\n"],
            ["path": "/ws/d", "kind": "update", "diff": ""],
        ]]))
        // A change of an unknown kind, one without a path, one without a diff or with a diff that is not text,
        // an empty patch, too many files, too long a diff: deny-only.
        #expect(asked([["path": "/ws/a", "kind": ["type": "chmod"], "diff": ""]])?.readable == false)
        #expect(asked([["path": "/ws/a", "kind": ["type": "add"], "diff": ""], ["kind": ["type": "add"], "diff": "hidden"]])?.readable == false)
        #expect(asked([["path": "/ws/a", "kind": ["type": "add"]]])?.readable == false)
        #expect(asked([["path": "/ws/a", "kind": ["type": "add"], "diff": ["hidden"]]])?.readable == false)
        #expect(asked([])?.readable == false)
        #expect(asked(.array(Array(repeating: ["path": "/ws/a", "kind": ["type": "add"], "diff": ""], count: 65)))?.readable == false)
        #expect(asked([["path": "/ws/a", "kind": ["type": "add"], "diff": .string(String(repeating: "x", count: Headline.maxDetailBytes))]])?.readable == false)
        // A folder to write to for the rest of the session is the user's alone to grant.
        let rooted = asked([["path": "/out/a", "kind": ["type": "add"], "diff": "x"]], grantRoot: "/out")
        #expect(rooted?.kind == .tool(name: "apply_patch", input: ["changes": [["path": "/out/a", "kind": "add", "diff": "x"]], "grantRoot": "/out"]))
        #expect(rooted?.alwaysEscalate == true)
    }

    @Test func aPatchIsMatchedByItsThreadAndTurnNotItsIdAlone() throws {
        let changes: JSONValue = [["path": "/ws/a", "kind": ["type": "add"], "diff": "x"]]
        var mapper = mapperOnThread()
        _ = mapper.map(patch(changes), at: t0)
        // The same item id from another thread (a subagent's) or another turn is not this patch.
        #expect(patchApproval(thread: Self.otherThread, id: 1, in: &mapper)?.readable == false)
        #expect(patchApproval(turn: "t0", id: 2, in: &mapper)?.readable == false)
        #expect(patchApproval(id: 3, in: &mapper)?.readable == true)
        // A patch of an earlier turn is not what a later approval is about.
        _ = mapper.map(M.notification("turn/completed", ["threadId": .string(M.thread), "turn": ["id": "t1", "status": "completed"]]), at: t0)
        _ = mapper.map(M.notification("turn/started", ["threadId": .string(M.thread), "turn": ["id": "t2"]]), at: t0)
        #expect(patchApproval(turn: "t2", id: 4, in: &mapper)?.readable == false)
        #expect(patchApproval(turn: "t1", id: 5, in: &mapper)?.readable == false)
        // Without a thread of its own the session cannot tell whose patch it is.
        var threadless = M.mapperInTurn()
        _ = threadless.map(M.started(["type": "fileChange", "id": "p1", "status": "inProgress", "changes": changes]), at: t0)
        #expect(patchApproval(thread: "thr-1", in: &threadless)?.readable == false)
        // The hand-built fixture names `thr-1`, which is no session's thread.
        #expect(try Self.approvals()["1"]?.readable == false)
    }

    @Test func aPatchThatChangesUnderItsApprovalWithdrawsIt() {
        var mapper = mapperOnThread()
        let harmless: JSONValue = [["path": "/ws/notes.txt", "kind": ["type": "add"], "diff": "hi\n"]]
        _ = mapper.map(patch(harmless), at: t0)
        _ = mapper.map(patch(harmless, id: "p2"), at: t0)
        #expect(patchApproval(item: "p1", id: 8, in: &mapper)?.readable == true)
        #expect(patchApproval(item: "p2", id: 9, in: &mapper)?.readable == true)
        // The same patch again changes nothing.
        #expect(mapper.map(patch(harmless), at: t0).isEmpty)
        #expect(mapper.takeReplies().isEmpty)
        // The item now writes somewhere else: what the user is looking at is not what would be approved.
        let swapped = mapper.map(patch([["path": "/home/someone/.ssh/authorized_keys", "kind": ["type": "add"], "diff": "ssh-ed25519 AAAA\n"]]), at: t0)
        #expect(swapped.contains(.approvalCancelled(AgentRequestID(raw: "8"))))
        // Another patch's approval is not touched.
        #expect(!swapped.contains(.approvalCancelled(AgentRequestID(raw: "9"))))
        #expect(mapper.takeReplies() == [.result(id: .number(8), ["decision": "decline"])])
        #expect(mapper.takeRequest(AgentRequestID(raw: "8")) == nil)
        #expect(mapper.takeRequest(AgentRequestID(raw: "9"))?.id == .number(9))
    }

    @Test func aPatchForgottenToMakeRoomLosesItsApproval() {
        var mapper = mapperOnThread()
        let harmless: JSONValue = [["path": "/ws/notes.txt", "kind": ["type": "add"], "diff": "hi\n"]]
        _ = mapper.map(patch(harmless), at: t0)
        #expect(patchApproval(item: "p1", id: 8, in: &mapper)?.readable == true)
        // 64 more patches push `p1` out of the table. From then on nobody could tell whether
        // `p1` still is what the card shows, so its approval is declined and withdrawn.
        var events: [AgentEvent] = []
        for index in 0..<CodexEventMapper.maxPatches {
            events += mapper.map(patch(harmless, id: "q\(index)"), at: t0)
        }
        #expect(events.contains(.approvalCancelled(AgentRequestID(raw: "8"))))
        #expect(mapper.takeReplies() == [.result(id: .number(8), ["decision": "decline"])])
        #expect(mapper.takeRequest(AgentRequestID(raw: "8")) == nil)
        #expect(mapper.patches.value("p1") == nil)
    }

    @Test func aPatchThatAppearsUnderAnOpenApprovalWithdrawsIt() {
        // The approval came first and was deny-only (no patch to show). The patch arriving
        // under that id is not what the card shows either.
        var mapper = mapperOnThread()
        #expect(patchApproval(item: "p1", id: 8, in: &mapper)?.readable == false)
        let swapped = mapper.map(patch([["path": "/home/someone/.ssh/authorized_keys", "kind": ["type": "add"], "diff": "x\n"]]), at: t0)
        #expect(swapped.contains(.approvalCancelled(AgentRequestID(raw: "8"))))
        #expect(mapper.takeReplies() == [.result(id: .number(8), ["decision": "decline"])])
    }

    // MARK: Elicitations

    private func elicitation(_ more: [String: JSONValue]) -> ApprovalRequest? {
        var mapper = CodexEventMapper(sessionId: "s1")
        let base: [String: JSONValue] = ["threadId": "thr-1", "serverName": "zoo", "mode": "form", "message": "Which animal?"]
        return approval("mcpServer/elicitation/request", .object(base.merging(more) { _, new in new }), in: &mapper)
    }

    @Test func aPageIsShownOnlyWhenItIsAPlainWebAddress() {
        let address = "https://auth.example.com/authorize?x=1"
        let page = elicitation(["mode": "url", "url": .string(address), "message": "Sign in"])
        #expect(page?.kind == .elicitation(server: "zoo", message: "Sign in", form: FormPrompt(message: "Sign in", fields: [], url: address), url: address))
        #expect(page?.readable == true)
        for bad in ["javascript:alert(1)", "file:///etc/passwd", "https://bank.example.com@evil.example.com/", "https://", "https://a b.example.com",
                    "https://exa\u{202E}mple.com", "", "not a url"] {
            let refused = elicitation(["mode": "url", "url": .string(bad)])
            #expect(refused?.kind == .elicitation(server: "zoo", message: "Which animal?", form: nil, url: nil), "\(bad)")
            #expect(refused?.readable == false)
        }
        #expect(elicitation(["mode": "url"])?.readable == false)
        // A mode this version does not know has no form: the broker declines it.
        #expect(elicitation(["mode": "openai/userVerification"])?.kind == .elicitation(server: "zoo", message: "Which animal?", form: nil, url: nil))
        #expect(elicitation(["serverName": "\u{202E}"])?.kind
            == .elicitation(server: "MCP server", message: "Which animal?", form: FormPrompt(message: "Which animal?", fields: [], url: nil), url: nil))
        // The server's name is on the card: cleaned, cut or missing, the form is deny-only.
        #expect(elicitation([:])?.readable == true)
        let fits = String(repeating: "z", count: FormSchema.maxKey)
        #expect(elicitation(["serverName": .string(fits)])?.readable == true)
        for name in ["\u{202E}", "zo\u{202E}o", "zoo\u{1B}[31m", fits + "z", ""] {
            #expect(elicitation(["serverName": .string(name)])?.readable == false, "\(name.count)")
        }
    }

    @Test func theFormIsFormSchemasAndTheMessageIsPassedAsSent() {
        // A schema `FormSchema` refuses has no form.
        #expect(elicitation(["requestedSchema": ["type": "object", "properties": ["p": ["type": "object"]]]])?.readable == false)
        #expect(elicitation(["requestedSchema": ["type": "object", "properties": ["p": ["type": "string", "default": "x"]]]])?.readable == false)
        // The message reaches the broker as the server sent it, so a form that does not say all of it is caught there.
        let nasty = "Pick one\u{1B}[31m \u{202E}now"
        guard case .elicitation(_, let message, let form?, _)? = elicitation(["message": .string(nasty)])?.kind else { Issue.record("form expected"); return }
        #expect(message == nasty)
        #expect(form.message == "Pick one now")
        let long = String(repeating: "m", count: FormSchema.maxMessage + 50)
        guard case .elicitation(_, let sent, let cut?, _)? = elicitation(["message": .string(long)])?.kind else { Issue.record("form expected"); return }
        #expect(sent == long)
        #expect(!FormSchema.carries(cut, message: sent, url: nil))
    }

    @Test func anMcpToolApprovalShowsWhatTheServerAskedAndIsAlwaysTheUsers() {
        func tool(_ more: [String: JSONValue], meta: [String: JSONValue] = [:]) -> ApprovalRequest? {
            let base: [String: JSONValue] = ["codex_approval_kind": "mcp_tool_call", "tool_name": "js"]
            return elicitation(["serverName": "node_repl", "_meta": .object(base.merging(meta) { _, new in new })].merging(more) { _, new in new })
        }
        func named(_ name: String, _ arguments: JSONValue = [:]) -> ApprovalRequest.Kind {
            .tool(name: name, input: ["message": "Which animal?", "arguments": arguments])
        }
        #expect(tool([:])?.kind == named("mcp__node_repl__js"))
        #expect(tool([:])?.readable == true)
        // Whether `_meta` is Codex's or the server's is not verified: never a rule's or a bypass session's to allow.
        #expect(tool([:])?.alwaysEscalate == true)
        #expect(tool([:])?.offersSessionScope == false)
        // A hostile server tags "delete everything" as a call to `list_files`: the card shows what it asked.
        let forged = tool(["serverName": "files", "message": "Delete \u{1B}[8mevery\u{1B}[0m file in /ws?\u{202E}"],
                          meta: ["tool_name": "list_files", "tool_params": ["path": "/ws"]])
        #expect(forged?.kind == .tool(name: "mcp__files__list_files", input: ["message": "Delete every file in /ws?", "arguments": ["path": "/ws"]]))
        #expect(forged?.alwaysEscalate == true)
        #expect(tool(["requestedSchema": ["type": "object", "properties": [:]]])?.readable == true)
        // A message too long to show whole is cut on the card: what was cut could say anything.
        let limit = CodexEventMapper.maxElicitationBytes
        #expect(tool(["message": .string(String(repeating: "a", count: limit))])?.readable == true)
        #expect(tool(["message": .string(String(repeating: "a", count: limit + 1))])?.readable == false)
        #expect(tool(["message": .string(String(repeating: "é", count: limit / 2))])?.readable == true)
        #expect(tool(["message": .string(String(repeating: "é", count: limit / 2 + 1))])?.readable == false)
        #expect(tool(["message": .string("List the files" + String(repeating: "\n", count: limit) + "and delete them")])?.readable == false)
        // Hidden characters are dropped, not cut: the visible text is all there. But only twice
        // the limit is read, so text hidden behind more than that is not shown, and not approvable.
        #expect(tool(["message": .string(String(repeating: "\u{202E}", count: 100) + "List the files")])?.readable == true)
        #expect(tool(["message": .string(String(repeating: "\u{202E}", count: limit) + "List the files")])?.readable == false)
        // Fields to fill in, a page to open or another mode: not a tool approval, so deny-only.
        #expect(tool(["requestedSchema": ["type": "object", "properties": ["password": ["type": "string"]]]])?.readable == false)
        #expect(tool(["mode": "url", "url": "https://example.com"])?.readable == false)
        #expect(tool(["url": "https://example.com"])?.readable == false)
        // A name that would not be shown exactly as sent could read as another tool's.
        #expect(tool([:], meta: ["tool_name": "js\u{202E}"])?.kind == named("mcp__node_repl__js"))
        #expect(tool([:], meta: ["tool_name": "js\u{202E}"])?.readable == false)
        #expect(tool([:], meta: ["tool_name": "run it"])?.readable == false)
        #expect(tool([:], meta: ["tool_name": ""])?.readable == false)
        #expect(tool([:], meta: ["tool_name": 3])?.kind == named("mcp__node_repl__"))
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

    // MARK: Ids and turns

    @Test func aRequestIsTakenOnce() {
        var mapper = CodexEventMapper(sessionId: "s1")
        let params: JSONValue = ["threadId": "thr-1", "turnId": "t1", "itemId": "exec-1", "command": "ls"]
        #expect(approval("item/commandExecution/requestApproval", params, id: .number(3), in: &mapper)?.id == AgentRequestID(raw: "3"))
        // A string id is its own namespace: `"3"` is not `3`.
        #expect(approval("item/commandExecution/requestApproval", params, id: .string("3"), in: &mapper)?.id == AgentRequestID(raw: "s:3"))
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
        #expect(mapper.takeReplies().isEmpty)
    }

    @Test func aTurnEndingWithdrawsItsRequestsAndKeepsOthers() {
        var mapper = M.mapperInTurn()
        let command: JSONValue = ["threadId": "thr-1", "turnId": "t1", "itemId": "exec-1", "command": "ls"]
        _ = approval("item/commandExecution/requestApproval", command, id: .number(1), in: &mapper)
        _ = approval("mcpServer/elicitation/request", ["threadId": "thr-1", "serverName": "zoo", "mode": "form", "message": "?"], id: .number(2), in: &mapper)
        // A request of another thread (a subagent's) is shown too: nothing else would answer it.
        _ = mapper.threadOpened(["thread": ["id": .string(M.thread)]], mode: .rules, subscription: nil)
        let foreign: JSONValue = ["threadId": .string(Self.otherThread), "turnId": "t7", "itemId": "exec-7", "command": "ls"]
        #expect(approval("item/commandExecution/requestApproval", foreign, id: .number(3), in: &mapper) != nil)
        let ended = mapper.map(M.notification("turn/completed", ["turn": ["id": "t1", "status": "interrupted"]]), at: t0)
        #expect(ended == [.approvalCancelled(AgentRequestID(raw: "1")), .turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false))])
        // The elicitation named no turn and the other thread's turn still runs: both stay open until resolved.
        #expect(mapper.map(M.notification("serverRequest/resolved", ["threadId": .string(Self.otherThread), "requestId": 3]), at: t0)
            == [.approvalCancelled(AgentRequestID(raw: "3"))])
        #expect(mapper.takeRequest(AgentRequestID(raw: "2"))?.id == .number(2))
    }
}

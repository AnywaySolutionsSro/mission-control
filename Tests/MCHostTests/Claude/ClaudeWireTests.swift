import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Recorded stream-json lines in `Tests/MCHostTests/Fixtures/agentscript/claude`, read by path.
enum ClaudeFixtures {
    static func url(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/agentscript/\(name)")
    }

    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: url(name))
    }

    /// One `Data` per line, without its newline, as the transport hands them over.
    static func lines(_ name: String) throws -> [Data] {
        try data("\(name).jsonl").split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
            .dropLast().map { Data($0) }
    }

    static func decoded(_ name: String) throws -> [ClaudeInbound?] {
        try lines(name).map { ClaudeInbound.decode($0) }
    }
}

/// C1: every inbound line is untrusted. Decoding is tolerant: what is not JSON or has no type is
/// dropped, what is unknown is named, and nothing throws.
struct ClaudeWireTests {
    static func decode(_ text: String) -> ClaudeInbound? {
        ClaudeInbound.decode(Data(text.utf8))
    }

    @Test func recordedLinesDecode() throws {
        let kinds = try ClaudeFixtures.decoded("claude/lines-basic").map { $0?.kindName }
        #expect(kinds == ["systemInit", "streamEvent", "assistant", "user", "result"])
    }

    @Test func theInitCarriesWhatTheSessionChecks() throws {
        let lines = try ClaudeFixtures.decoded("claude/lines-basic")
        guard case .systemInit(let initial) = try #require(lines[0]) else { Issue.record("not init"); return }
        #expect(initial.sessionId == "00000000-0000-4000-8000-000000000001")
        #expect(initial.model == "claude-haiku-5-5")
        #expect(initial.permissionMode == "default")
        #expect(initial.apiKeySource == "none")
        #expect(initial.cwd == "/tmp/octopod-fixture/work")
        #expect(initial.version == "2.1.332")
        #expect(initial.mcpServers == [ClaudeMcpServerState(name: "example-server", status: "pending")])
        #expect(initial.capabilities.contains("interrupt_cancel_queued_v1"))
    }

    @Test func aRecordedTurnDecodesItsParts() throws {
        let lines = try ClaudeFixtures.decoded("claude/lines-basic")
        #expect(lines[1] == .streamEvent(ClaudeStreamEvent(
            type: "content_block_delta", index: 0, delta: .text("started"), block: nil,
            messageId: "msg_000000000000000000000001", parentToolUseId: nil,
            uuid: "00000000-0000-4000-8000-000000000004")))
        guard case .assistant(let assistant) = try #require(lines[2]),
              case .user(let user) = try #require(lines[3]),
              case .result(let result) = try #require(lines[4])
        else { Issue.record("wrong kinds"); return }
        let input = JSONValue.object(["command": .string("echo hi"), "description": .string("Print hi via echo")])
        #expect(assistant.content == [.toolUse(id: "toolu_000000000000000000000001", name: "Bash", input: input)])
        #expect(assistant.messageId == "msg_000000000000000000000002")
        #expect(assistant.model == "claude-haiku-5-5")
        #expect(assistant.uuid == "00000000-0000-4000-8000-000000000005")
        #expect(assistant.parentToolUseId == nil)
        #expect(user.content == [.toolResult(toolUseId: "toolu_000000000000000000000001", content: .string("hi"), isError: false)])
        #expect(user.toolUseResult?["stdout"] == .string("hi"))
        #expect(!user.isReplay)
        #expect(result.subtype == "success")
        #expect(!result.isError)
        #expect(result.text == "hi\ndone")
        #expect(result.stopReason == "end_turn")
        #expect(result.terminalReason == "completed")
        #expect(result.permissionDenials == 0)
        #expect(result.modelUsage == [ClaudeModelUsage(
            model: "claude-haiku-5-5", inputTokens: 4, outputTokens: 210, cacheReadInputTokens: 58401,
            cacheCreationInputTokens: 36133, contextWindow: 1_000_000)])
        #expect(abs((result.totalCostUSD ?? 0) - 0.00791601) < 0.000001)
    }

    @Test func recordedPermissionLinesDecode() throws {
        let lines = try ClaudeFixtures.decoded("claude/lines-permissions")
        #expect(lines.map { $0?.kindName } == [
            "controlRequest", "controlRequest", "controlRequest", "controlRequest", "controlCancel",
            "controlRequest", "controlRequest", "controlResponse", "controlResponse",
        ])
        guard case .controlRequest(let id, .canUseTool(let write)) = try #require(lines[0]) else {
            Issue.record("not a tool request"); return
        }
        #expect(id == "00000000-0000-4000-8000-000000000008")
        #expect(write.toolName == "Write")
        #expect(write.displayName == "Write")
        #expect(write.description == "a.txt")
        #expect(write.toolUseId == "toolu_000000000000000000000002")
        #expect(write.input["content"] == .string("ORIGINAL"))
        #expect(write.suggestions == [.object([
            "type": .string("setMode"), "mode": .string("acceptEdits"), "destination": .string("session"),
        ])])
        guard case .controlRequest(_, .canUseTool(let touch)) = try #require(lines[1]),
              case .controlRequest(_, .canUseTool(let perl)) = try #require(lines[3])
        else { Issue.record("not tool requests"); return }
        #expect(touch.blockedPath == "/tmp/octopod-fixture/work/b.txt")
        #expect(perl.decisionReason == "This command requires approval")
        #expect(lines[4] == .controlCancel(id: "00000000-0000-4000-8000-000000000011"))
        #expect(lines[7] == .controlResponse(id: "req_baa0124c", .success(.object(["mode": .string("acceptEdits")]))))
        guard case .controlResponse(let failedId, .failure(let error)) = try #require(lines[8]) else {
            Issue.record("not an error"); return
        }
        #expect(failedId == "req_probe_bypass")
        #expect(error.code == "bypass_not_launched")
        #expect(error.message.hasPrefix("Cannot set permission mode"))
    }

    @Test func questionsAndPlansArriveAsToolRequests() throws {
        let lines = try ClaudeFixtures.decoded("claude/lines-permissions")
        guard case .controlRequest(_, .canUseTool(let question)) = try #require(lines[2]),
              case .controlRequest(_, .canUseTool(let plan)) = try #require(lines[6])
        else { Issue.record("not tool requests"); return }
        #expect(question.toolName == "AskUserQuestion")
        #expect(question.suggestions.isEmpty)
        #expect(question.input["questions"] != nil)
        #expect(plan.toolName == "ExitPlanMode")
        #expect(plan.input["plan"]?.stringValue?.hasPrefix("Create `z.txt`") == true)
    }

    @Test func recordedTaskLinesDecode() throws {
        let lines = try ClaudeFixtures.decoded("claude/lines-tasks")
        #expect(lines.map { $0?.kindName } == [
            "system", "system", "system", "system", "system", "system", "commandLifecycle", "rateLimit",
        ])
        guard case .system(let subtype, let body) = try #require(lines[1]) else { Issue.record("not system"); return }
        #expect(subtype == "background_tasks_changed")
        #expect(body["tasks"] != nil)
        #expect(lines[6] == .commandLifecycle(
            uuid: UUID(uuidString: "00000000-0000-4000-8000-000000000028")!, state: "queued"))
        #expect(lines[7] == .rateLimit(ClaudeRateLimit(
            status: "allowed_warning", kind: "seven_day", utilization: 0.44,
            resetsAt: Date(timeIntervalSince1970: 1_796_446_800), isUsingOverage: false,
            unifiedWindows: ["seven_day": ["utilization": 0.44, "resetsAt": 1_796_446_800, "status": "allowed"]])))
    }

    @Test func malformedLinesAreDroppedOrNamed() throws {
        let lines = try ClaudeFixtures.decoded("claude/lines-malformed")
        #expect(lines == [
            nil, nil, .unknown(type: "hologram"), .unknown(type: "assistant"), .unknown(type: "user"),
            .unknown(type: "control_request"), .controlRequest(id: "r1", .other(subtype: "can_use_tool")),
            .unknown(type: "result"), nil, nil, nil, .unknown(type: "command_lifecycle"), nil,
        ])
    }

    @Test func unknownAndMalformedLinesAreHarmless() {
        #expect(Self.decode("{\"type\":\"hologram\",\"x\":1}") == .unknown(type: "hologram"))
        #expect(Self.decode("not json") == nil)
        #expect(Self.decode("{\"type\":\"assistant\"}") == .unknown(type: "assistant"))
        #expect(Self.decode("{\"type\":\"rm -rf ~\"}") == .unknown(type: "invalid"))
        #expect(Self.decode("{\"type\":\"\(String(repeating: "a", count: 65))\"}") == .unknown(type: "invalid"))
        #expect(Self.decode("{\"type\":\"system\"}") == .unknown(type: "system"))
        #expect(Self.decode("{\"type\":\"system\",\"subtype\":\"init\"}") == .unknown(type: "system"))
        #expect(Self.decode("{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"a b\"}") == .unknown(type: "system"))
        #expect(Self.decode("{\"type\":\"stream_event\",\"event\":{}}") == .unknown(type: "stream_event"))
        #expect(Self.decode("{\"type\":\"control_request\",\"request_id\":\"r\"}") == .unknown(type: "control_request"))
        #expect(Self.decode("{\"type\":\"control_response\"}") == .unknown(type: "control_response"))
        #expect(Self.decode("{\"type\":\"control_response\",\"response\":{\"subtype\":\"maybe\",\"request_id\":\"r\"}}")
            == .unknown(type: "control_response"))
        #expect(Self.decode("{\"type\":\"control_cancel_request\"}") == .unknown(type: "control_cancel_request"))
        #expect(Self.decode("{\"type\":\"command_lifecycle\",\"command_uuid\":\"\(UUID())\"}")
            == .unknown(type: "command_lifecycle"))
        #expect(Self.decode("{\"type\":\"rate_limit_event\"}") == .unknown(type: "rate_limit_event"))
        #expect(Self.decode("{\"type\":\"rate_limit_event\",\"rate_limit_info\":{}}") == .unknown(type: "rate_limit_event"))
        #expect(Self.decode("{\"type\":\"auth_status\"}") == .unknown(type: "auth_status"))
    }

    @Test func aDeeplyNestedLineIsDroppedWithoutCrashing() {
        let depth = 100_000
        let line = "{\"type\":\"x\",\"a\":" + String(repeating: "[", count: depth) + String(repeating: "]", count: depth) + "}"
        #expect(Self.decode(line) == nil)
    }

    @Test func messagesKeepTheirBlocksAndTheirParent() {
        let line = """
            {"type":"assistant","parent_tool_use_id":"toolu_parent","uuid":"u1","error":"authentication_failed",\
            "message":{"content":[{"type":"text","text":"hi"},{"type":"thinking","thinking":"hmm"},\
            {"type":"image","source":{}},{"type":"server_tool_use"},{"type":"tool_use","name":"Bash"},\
            {"type":"tool_result","tool_use_id":"t1","content":[{"type":"text","text":"x"}],"is_error":true},\
            {"type":"tool_result","content":"no id"},{"no":"type"},"not an object",\
            {"type":"tool_use","id":"t2","name":"Read"},{"type":"tool_result","tool_use_id":"t3"}]}}
            """
        guard case .assistant(let message) = Self.decode(line) else { Issue.record("not assistant"); return }
        #expect(message.parentToolUseId == "toolu_parent")
        #expect(message.error == "authentication_failed")
        #expect(message.content == [
            .text("hi"), .thinking("hmm"), .image, .other(type: "server_tool_use"), .other(type: "tool_use"),
            .toolResult(toolUseId: "t1", content: .array([.object(["type": .string("text"), "text": .string("x")])]),
                        isError: true),
            .other(type: "tool_result"), .other(type: "invalid"), .other(type: "invalid"),
            .toolUse(id: "t2", name: "Read", input: .null), .toolResult(toolUseId: "t3", content: .null, isError: false),
        ])
    }

    @Test func aReplayedUserLineIsMarked() {
        let line = """
            {"type":"user","isReplay":true,"isSynthetic":true,"uuid":"11111111-1111-4111-8111-111111111111",\
            "message":{"role":"user","content":"Say the word ok."}}
            """
        guard case .user(let message) = Self.decode(line) else { Issue.record("not user"); return }
        #expect(message.isReplay)
        #expect(message.isSynthetic)
        #expect(message.content == [.text("Say the word ok.")])
        #expect(message.uuid == "11111111-1111-4111-8111-111111111111")
    }

    @Test func aMessageKeepsOnlyABoundedNumberOfBlocks() {
        let blocks = Array(repeating: "{\"type\":\"text\",\"text\":\"a\"}", count: 600).joined(separator: ",")
        guard case .assistant(let message) = Self.decode("{\"type\":\"assistant\",\"message\":{\"content\":[\(blocks)]}}")
        else { Issue.record("not assistant"); return }
        #expect(message.content.count == ClaudeWireRead.maxItems)
    }

    @Test func anOverlongOrOddIdIsNotKept() {
        let long = String(repeating: "a", count: 200)
        let line = "{\"type\":\"user\",\"uuid\":\"\(long)\",\"parent_tool_use_id\":\"a b\",\"message\":{\"content\":\"x\"}}"
        guard case .user(let message) = Self.decode(line) else { Issue.record("not user"); return }
        #expect(message.uuid == nil)
        #expect(message.parentToolUseId == nil)
    }

    @Test func streamEventsCarryTheirDelta() {
        func event(_ body: String) -> ClaudeStreamEvent? {
            guard case .streamEvent(let event) = Self.decode("{\"type\":\"stream_event\",\"event\":\(body)}") else { return nil }
            return event
        }
        #expect(event("{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"t\"}}")?
            .delta == .thinking("t"))
        #expect(event("{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\"}}")?
            .delta == .inputJSON("{"))
        #expect(event("{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"signature_delta\"}}")?.delta == .other(type: "signature_delta"))
        #expect(event("{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\"}}")?.delta == .other(type: "text_delta"))
        #expect(event("{\"type\":\"content_block_delta\",\"index\":1.5}")?.index == nil)
        #expect(event("{\"type\":\"content_block_delta\",\"delta\":{}}")?.delta == .other(type: "invalid"))
        let start = event("{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}")
        #expect(start?.block == .text(""))
        #expect(start?.delta == nil)
        #expect(event("{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\"}}")?.messageId == "msg_1")
    }

    @Test func otherSystemLinesKeepTheirBody() {
        guard case .system(let subtype, let body) = Self.decode("{\"type\":\"system\",\"subtype\":\"status\",\"status\":\"compacting\"}")
        else { Issue.record("not system"); return }
        #expect(subtype == "status")
        #expect(body["status"] == .string("compacting"))
    }

    @Test func authStatusIsRead() {
        #expect(Self.decode("{\"type\":\"auth_status\",\"isAuthenticating\":true,\"output\":[]}")
            == .authStatus(isAuthenticating: true, error: nil))
        #expect(Self.decode("{\"type\":\"auth_status\",\"isAuthenticating\":false,\"error\":\"expired\"}")
            == .authStatus(isAuthenticating: false, error: "expired"))
    }

    @Test func aRateLimitWithoutTheOptionalFieldsIsRead() {
        #expect(Self.decode("{\"type\":\"rate_limit_event\",\"rate_limit_info\":{\"status\":\"rejected\",\"resetsAt\":\"soon\"}}")
            == .rateLimit(ClaudeRateLimit(status: "rejected", kind: nil, utilization: nil, resetsAt: nil, isUsingOverage: false)))
    }

    @Test(arguments: ["..", "--resume", "-p", "s1", "00000000-0000-4000-8000-00000000000X", "a b"])
    func aSessionIdThatIsNotAUuidIsNotKept(_ id: String) {
        #expect(Self.decode("{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"\(id)\"}") == .unknown(type: "system"))
        guard case .result(let result) = Self.decode("{\"type\":\"result\",\"subtype\":\"success\",\"session_id\":\"\(id)\"}")
        else { Issue.record("not result"); return }
        #expect(result.sessionId == nil)
    }

    @Test func aLineOverTheBoundIsDropped() {
        let padding = String(repeating: "a", count: ClaudeInbound.maxLineBytes)
        #expect(Self.decode("{\"type\":\"user\",\"x\":\"\(padding)\"}") == nil)
    }

    @Test func theAccountNeverSurvivesAControlResponse() throws {
        let payload = try ClaudeFixtures.data("claude/initialize-reply.json")
        let line = Data("{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"init_1\",\"response\":".utf8)
            + payload + Data("}}".utf8)
        guard case .controlResponse(let id, .success(let reply)) = ClaudeInbound.decode(line) else {
            Issue.record("not a response"); return
        }
        #expect(id == "init_1")
        let text = String(describing: reply)
        #expect(!text.contains("someone@example.com"))
        #expect(!text.contains("@"))
        #expect(!text.contains("Example Org"))
        #expect(reply["account"] == .object(["subscriptionType": .string("Claude Ultra"), "apiProvider": .string("firstParty")]))
        #expect(ClaudeInitializeReply(reply)?.subscription == "Claude Ultra")
    }

    @Test func personalFieldsAreRemovedAtAnyDepth() {
        let line = """
            {"type":"control_response","response":{"subtype":"success","request_id":"u1","response":\
            {"account":"someone@example.com","session":{"email":"a@b.c","organization_name":"Org","n":1},\
            "list":[{"emailAddress":"a@b.c","k":true}]}}}
            """
        #expect(Self.decode(line) == .controlResponse(id: "u1", .success(.object([
            "account": .null, "session": .object(["n": .number(1)]), "list": .array([.object(["k": .bool(true)])]),
        ]))))
    }

    @Test func aResultWithoutModelUsageHasNone() {
        guard case .result(let result) = Self.decode("{\"type\":\"result\",\"subtype\":\"success\",\"modelUsage\":[]}")
        else { Issue.record("not result"); return }
        #expect(result.modelUsage.isEmpty)
        #expect(result.text == nil)
    }

    @Test func anInitSkipsServersWithoutANameOrStatus() {
        let line = """
            {"type":"system","subtype":"init","session_id":"00000000-0000-4000-8000-000000000001","mcp_servers":[{"name":"a"},{"status":"x"},\
            {"name":"b","status":"connected"}]}
            """
        guard case .systemInit(let initial) = Self.decode(line) else { Issue.record("not init"); return }
        #expect(initial.mcpServers == [ClaudeMcpServerState(name: "b", status: "connected")])
        #expect(initial.apiKeySource == nil)
    }

    @Test func aResultWithoutUsageIsRead() {
        let line = """
            {"type":"result","subtype":"error_during_execution","is_error":true,\
            "permission_denials":[{"tool_name":"Bash"}],"modelUsage":{"m":{"inputTokens":1.5},"n":"x"}}
            """
        guard case .result(let result) = Self.decode(line) else { Issue.record("not result"); return }
        #expect(result.isError)
        #expect(result.permissionDenials == 1)
        #expect(result.totalCostUSD == nil)
        #expect(result.modelUsage == [ClaudeModelUsage(
            model: "m", inputTokens: 0, outputTokens: 0, cacheReadInputTokens: 0, cacheCreationInputTokens: 0,
            contextWindow: nil)])
    }

    @Test func anElicitationIsRead() {
        let line = """
            {"type":"control_request","request_id":"e1","request":{"subtype":"elicitation",\
            "mcp_server_name":"github","message":"Pick a repo","mode":"form","elicitation_id":"el-1",\
            "requested_schema":{"type":"object","properties":{"repo":{"type":"string"}}},\
            "property_order":["repo"]}}
            """
        #expect(Self.decode(line) == .controlRequest(id: "e1", .elicitation(ClaudeElicitation(
            serverName: "github", message: "Pick a repo", mode: "form", url: nil, elicitationId: "el-1",
            schema: .object(["type": .string("object"), "properties": .object(["repo": .object(["type": .string("string")])])]),
            propertyOrder: ["repo"]))))
        let unnamed = "{\"type\":\"control_request\",\"request_id\":\"e2\",\"request\":{\"subtype\":\"elicitation\"}}"
        #expect(Self.decode(unnamed) == .controlRequest(id: "e2", .other(subtype: "elicitation")))
    }

    @Test func otherControlRequestsAreNamed() {
        let line = "{\"type\":\"control_request\",\"request_id\":\"h1\",\"request\":{\"subtype\":\"hook_callback\"}}"
        #expect(Self.decode(line) == .controlRequest(id: "h1", .other(subtype: "hook_callback")))
        let odd = "{\"type\":\"control_request\",\"request_id\":\"h2\",\"request\":{\"subtype\":\"a b\"}}"
        #expect(Self.decode(odd) == .controlRequest(id: "h2", .other(subtype: "invalid")))
    }

    @Test func aToolRequestWithoutInputHasNullInput() {
        let line = "{\"type\":\"control_request\",\"request_id\":\"t\",\"request\":{\"subtype\":\"can_use_tool\",\"tool_name\":\"Bash\"}}"
        guard case .controlRequest(_, .canUseTool(let request)) = Self.decode(line) else { Issue.record("no"); return }
        #expect(request.input == .null)
        #expect(request.toolUseId == nil)
    }

    @Test func aControlErrorWithoutTextIsStillAnError() {
        let line = "{\"type\":\"control_response\",\"response\":{\"subtype\":\"error\",\"request_id\":\"r\"}}"
        #expect(Self.decode(line) == .controlResponse(id: "r", .failure(ClaudeControlError(message: "", code: nil))))
        let success = "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"r\"}}"
        #expect(Self.decode(success) == .controlResponse(id: "r", .success(.null)))
    }

    @Test func everyKindHasAName() {
        let message = ClaudeMessage(
            uuid: nil, messageId: nil, model: nil, parentToolUseId: nil, content: [], isReplay: false,
            isSynthetic: false, error: nil, toolUseResult: nil)
        let samples: [(ClaudeInbound, String)] = [
            (.assistant(message), "assistant"), (.user(message), "user"),
            (.controlCancel(id: "x"), "controlCancel"), (.authStatus(isAuthenticating: false, error: nil), "authStatus"),
            (.unknown(type: "x"), "unknown"),
        ]
        for (inbound, name) in samples {
            #expect(inbound.kindName == name)
        }
    }

    // MARK: Initialize

    @Test func theAccountsEmailNeverSurvivesDecoding() throws {
        let data = try ClaudeFixtures.data("claude/initialize-reply.json")
        #expect(String(decoding: data, as: UTF8.self).contains("someone@example.com"))
        let reply = try #require(ClaudeInitializeReply.decode(data))
        #expect(reply.subscription == "Claude Ultra")
        #expect(reply.apiProvider == "firstParty")
        #expect(!String(describing: reply).contains("@"))
        #expect(!String(describing: reply).contains("Example Org"))
    }

    @Test func theInitializeReplyCarriesTheCatalog() throws {
        let reply = try #require(ClaudeInitializeReply.decode(ClaudeFixtures.data("claude/initialize-reply.json")))
        #expect(reply.version == "2.1.332")
        #expect(reply.permissionMode == "default")
        #expect(reply.commands.map(\.name) == ["example-skill", "compact", "example-plugin:example-skill"])
        #expect(reply.commands[1].builtin)
        #expect(reply.commands[1].argumentHint == "<optional custom summarization instructions>")
        #expect(reply.commands[2].aliases == ["example-alias"])
        #expect(reply.agents.map(\.name) == ["example-agent", "example-agent-two"])
        #expect(reply.agents[0].model == "opus")
        #expect(reply.models.map(\.value) == ["default", "opus"])
        #expect(reply.models[1].displayName == "Opus 5.5")
        #expect(reply.models[1].effortLevels == ["low", "medium", "high", "xhigh", "max"])
        #expect(reply.capabilities.contains("get_usage_detached_v1"))
    }

    @Test func aBrokenInitializeReplyIsTolerated() {
        #expect(ClaudeInitializeReply.decode(Data("[]".utf8)) == nil)
        #expect(ClaudeInitializeReply.decode(Data("nope".utf8)) == nil)
        let sparse = ClaudeInitializeReply.decode(Data("""
            {"commands":[{"description":"no name"},{"name":"x"}],"agents":[{"name":"a"}],\
            "models":[{"displayName":"no value"},{"value":"m"}]}
            """.utf8))
        #expect(sparse?.agents == [ClaudeAgentEntry(name: "a", description: "", model: nil)])
        #expect(sparse?.models.map(\.value) == ["m"])
        #expect(sparse?.commands == [ClaudeCommandEntry(name: "x", description: "", argumentHint: "", aliases: [], builtin: false)])
        #expect(sparse?.subscription == nil)
    }
}

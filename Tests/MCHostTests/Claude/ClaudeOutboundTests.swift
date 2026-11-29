import Foundation
import MCProtocol
import Testing
@testable import MCHost

extension ClaudeOutbound {
    static let sampleUUID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!

    /// One of every case, with the settings-file suggestions a hostile or careless caller could pass.
    static let allSamples: [ClaudeOutbound] = [
        .initialize, .interrupt, .setModel("opus"), .setPermissionMode("plan"), .applyFlagSettings(effort: "high"),
        .setMaxThinkingTokens(8_000), .setMaxThinkingTokens(nil),
        .user(uuid: sampleUUID, text: "hi", images: []),
        .user(uuid: sampleUUID, text: "look", images: [ClaudeImage(mediaType: "image/png", base64: "iVBORw0K")]),
        .cancelAsyncMessage(sampleUUID),
        .allow(requestId: "a1", updatedInput: .object(["x": .number(1)]), sessionSuggestions: ClaudeOutboundTests.suggestions),
        .allow(requestId: "a2", updatedInput: nil, sessionSuggestions: []),
        .deny(requestId: "d1", message: "no"),
        .fileSuggestions("Sour"), .mcpStatus, .mcpReconnect("github"), .mcpToggle("github", false),
        .getContextUsage, .getUsage, .getSessionCost, .rewindFiles(userMessageId: "u1", dryRun: true),
        .renameSession("Title"), .stopTask("b1"), .getTaskOutput("b1"), .listPermissionRules, .getHooksListing,
        .getSettings, .reloadPlugins, .reloadSkills,
        .elicitationResult(requestId: "e1", accepted: true, content: .object(["repo": .string("octopod")])),
        .elicitationResult(requestId: "e2", accepted: false, content: nil),
    ]
}

/// C1: what Octopod writes to `claude`'s stdin is built only from `ClaudeOutbound`. A message
/// that is not a case cannot be sent; §7.2's banned requests are not cases.
struct ClaudeOutboundTests {
    static let session = JSONValue.object([
        "type": .string("addRules"), "behavior": .string("allow"), "destination": .string("session"),
    ])
    static let suggestions: [JSONValue] = [
        session,
        .object(["type": .string("addRules"), "behavior": .string("allow"), "destination": .string("localSettings")]),
        .object(["type": .string("addRules"), "destination": .string("userSettings")]),
        .object(["type": .string("addRules"), "destination": .string("projectSettings")]),
        .object(["type": .string("addRules"), "destination": .string("cliArg")]),
        .object(["type": .string("addRules")]),
        .object(["destination": .number(1)]),
        .string("session"),
        .object(["type": .string("setMode"), "mode": .string("bypassPermissions"), "destination": .string("session")]),
        .object(["type": .string("setMode"), "mode": .string("acceptEdits"), "destination": .string("session")]),
        .object(["type": .string("addDirectories"), "directories": .array([.string("/")]), "destination": .string("session")]),
        .object(["type": .string("removeRules"), "destination": .string("session")]),
    ]

    static func text(_ message: ClaudeOutbound, _ requestId: String = "req_1") -> String {
        String(decoding: message.line(requestId: requestId), as: UTF8.self)
    }

    static func json(_ message: ClaudeOutbound, _ requestId: String = "req_1") throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: message.line(requestId: requestId))
    }

    @Test func outboundNeverNamesABannedSubtype() {
        let all = ClaudeOutbound.allSamples.map { Self.text($0, "r") }.joined()
        #expect(!all.contains("update_settings"))
        #expect(!all.contains("userSettings"))
        #expect(!all.contains("localSettings"))
        #expect(!all.contains("projectSettings"))
        #expect(!all.contains("dangerously"))
        #expect(!all.contains("mcp_set_servers"))
        #expect(!all.contains("bypassPermissions"))
    }

    @Test func everyLineIsOneLineOfJSON() throws {
        for message in ClaudeOutbound.allSamples + [.user(uuid: ClaudeOutbound.sampleUUID, text: "a\nb\r\u{2028}", images: [])] {
            let line = message.line(requestId: "r")
            #expect(!line.contains(UInt8(ascii: "\n")))
            #expect(!line.contains(UInt8(ascii: "\r")))
            #expect(throws: Never.self) { try JSONDecoder().decode(JSONValue.self, from: line) }
        }
    }

    @Test func anAllowEchoesOnlySessionSuggestions() throws {
        let line = try Self.json(.allow(requestId: "a1", updatedInput: nil, sessionSuggestions: Self.suggestions))
        #expect(line == .object([
            "type": .string("control_response"),
            "response": .object([
                "subtype": .string("success"), "request_id": .string("a1"),
                "response": .object(["behavior": .string("allow"), "updatedPermissions": .array([Self.session])]),
            ]),
        ]))
    }

    @Test func anAllowWithoutSessionSuggestionsSendsNone() throws {
        let line = try Self.json(.allow(requestId: "a1", updatedInput: .object(["answers": .object([:])]),
                                        sessionSuggestions: Array(Self.suggestions.dropFirst())))
        #expect(line["response"]?["response"] == .object([
            "behavior": .string("allow"), "updatedInput": .object(["answers": .object([:])]),
        ]))
    }

    @Test func aDenyCarriesItsMessage() throws {
        #expect(try Self.json(.deny(requestId: "d1", message: "Not today")) == .object([
            "type": .string("control_response"),
            "response": .object([
                "subtype": .string("success"), "request_id": .string("d1"),
                "response": .object(["behavior": .string("deny"), "message": .string("Not today")]),
            ]),
        ]))
    }

    @Test func controlRequestsHaveTheirExactShape() {
        #expect(Self.text(.initialize)
            == #"{"request":{"subtype":"initialize"},"request_id":"req_1","type":"control_request"}"#)
        #expect(Self.text(.applyFlagSettings(effort: "low"))
            == #"{"request":{"settings":{"effortLevel":"low"},"subtype":"apply_flag_settings"},"request_id":"req_1","type":"control_request"}"#)
        #expect(Self.text(.setMaxThinkingTokens(8_000))
            == #"{"request":{"max_thinking_tokens":8000,"subtype":"set_max_thinking_tokens"},"request_id":"req_1","type":"control_request"}"#)
        #expect(Self.text(.setMaxThinkingTokens(nil))
            == #"{"request":{"max_thinking_tokens":null,"subtype":"set_max_thinking_tokens"},"request_id":"req_1","type":"control_request"}"#)
    }

    @Test(arguments: [
        (ClaudeOutbound.interrupt, JSONValue.object(["subtype": .string("interrupt")])),
        (.setModel("sonnet"), .object(["subtype": .string("set_model"), "model": .string("sonnet")])),
        (.setPermissionMode("acceptEdits"), .object(["subtype": .string("set_permission_mode"), "mode": .string("acceptEdits")])),
        (.cancelAsyncMessage(ClaudeOutbound.sampleUUID),
         .object(["subtype": .string("cancel_async_message"), "message_uuid": .string("11111111-1111-4111-8111-111111111111")])),
        (.fileSuggestions("Src"), .object(["subtype": .string("file_suggestions"), "query": .string("Src")])),
        (.mcpStatus, .object(["subtype": .string("mcp_status")])),
        (.mcpReconnect("gh"), .object(["subtype": .string("mcp_reconnect"), "serverName": .string("gh")])),
        (.mcpToggle("gh", true), .object(["subtype": .string("mcp_toggle"), "serverName": .string("gh"), "enabled": .bool(true)])),
        (.getContextUsage, .object(["subtype": .string("get_context_usage")])),
        (.getUsage, .object(["subtype": .string("get_usage")])),
        (.getSessionCost, .object(["subtype": .string("get_session_cost")])),
        (.rewindFiles(userMessageId: "u1", dryRun: false),
         .object(["subtype": .string("rewind_files"), "user_message_id": .string("u1"), "dry_run": .bool(false)])),
        (.renameSession("New title"), .object(["subtype": .string("rename_session"), "title": .string("New title"), "source": .string("host")])),
        (.stopTask("b1"), .object(["subtype": .string("stop_task"), "task_id": .string("b1")])),
        (.getTaskOutput("b1"), .object(["subtype": .string("get_task_output"), "task_id": .string("b1")])),
        (.listPermissionRules, .object(["subtype": .string("list_permission_rules")])),
        (.getHooksListing, .object(["subtype": .string("get_hooks_listing")])),
        (.getSettings, .object(["subtype": .string("get_settings")])),
        (.reloadPlugins, .object(["subtype": .string("reload_plugins")])),
        (.reloadSkills, .object(["subtype": .string("reload_skills")])),
    ])
    func eachRequestHasItsBody(_ message: ClaudeOutbound, _ request: JSONValue) throws {
        #expect(try Self.json(message, "req_9") == .object([
            "type": .string("control_request"), "request_id": .string("req_9"), "request": request,
        ]))
    }

    @Test func aUserLineCarriesOurUuidAndItsText() throws {
        #expect(try Self.json(.user(uuid: ClaudeOutbound.sampleUUID, text: "hi \"there\"", images: [])) == .object([
            "type": .string("user"), "uuid": .string("11111111-1111-4111-8111-111111111111"),
            "parent_tool_use_id": .null,
            "message": .object(["role": .string("user"), "content": .string("hi \"there\"")]),
        ]))
    }

    @Test func imagesGoBeforeTheText() throws {
        let image = ClaudeImage(mediaType: "image/jpeg", base64: "/9j/4AAQ")
        let line = try Self.json(.user(uuid: ClaudeOutbound.sampleUUID, text: "what is this", images: [image]))
        #expect(line["message"]?["content"] == .array([
            .object(["type": .string("image"), "source": .object([
                "type": .string("base64"), "media_type": .string("image/jpeg"), "data": .string("/9j/4AAQ"),
            ])]),
            .object(["type": .string("text"), "text": .string("what is this")]),
        ]))
    }

    @Test func anElicitationAnswerAcceptsOrDeclines() throws {
        let accept = try Self.json(.elicitationResult(requestId: "e1", accepted: true, content: .object(["a": .bool(true)])))
        #expect(accept["response"]?["response"] == .object(["action": .string("accept"), "content": .object(["a": .bool(true)])]))
        #expect(accept["response"]?["request_id"] == .string("e1"))
        let decline = try Self.json(.elicitationResult(requestId: "e2", accepted: false, content: .object(["a": .bool(true)])))
        #expect(decline["response"]?["response"] == .object(["action": .string("decline")]))
        let empty = try Self.json(.elicitationResult(requestId: "e3", accepted: true, content: nil))
        #expect(empty["response"]?["response"] == .object(["action": .string("accept")]))
    }

    @Test func stringsAreEscaped() throws {
        let text = "q\" b\\ \u{1}\u{1F} \t\n\r\u{8}\u{C} é 🐙 /"
        let line = Self.text(.setModel(text))
        #expect(line.contains(#""model":"q\" b\\ \u0001\u001f \t\n\r\b\f é 🐙 /""#))
        #expect(try Self.json(.setModel(text))["request"]?["model"] == .string(text))
    }

    @Test func numbersAreWrittenAsJSON() {
        let value = JSONValue.array([
            .number(1), .number(-2.5), .number(1e300), .number(.nan), .number(.infinity), .number(0.1), .bool(false),
            .null,
        ])
        let line = Self.text(.allow(requestId: "a", updatedInput: value, sessionSuggestions: []))
        #expect(line.contains(#""updatedInput":[1,-2.5,1e+300,null,null,0.1,false,null]"#))
    }

    @Test func everyCaseHasAName() {
        let names = Set(ClaudeOutbound.allSamples.map(\.name))
        #expect(names.count == 27)
        #expect(names.contains("allow"))
        #expect(names.contains("apply_flag_settings"))
    }

    @Test func aRefusalIsAnErrorAndNeverAnAllow() throws {
        let line = ClaudeOutbound.refuse(requestId: "h1").line(requestId: "ignored")
        let value = try JSONDecoder().decode(JSONValue.self, from: line)
        #expect(value == [
            "type": "control_response",
            "response": ["subtype": "error", "request_id": "h1", "error": "Octopod does not handle this request."],
        ])
        #expect(ClaudeOutbound.refuse(requestId: "h1").name == "refuse")
        #expect(!String(decoding: line, as: UTF8.self).contains("allow"))
    }
}

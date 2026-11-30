import Foundation
import MCProtocol

/// An image attached to a user message, already validated and base64-encoded by the host.
struct ClaudeImage: Sendable, Equatable {
    /// `image/png`, `image/jpeg`, `image/gif` or `image/webp`.
    let mediaType: String
    let base64: String
}

/// Everything Octopod can write to `claude`'s stdin (spec §4.1, §7.2). A message that is not a
/// case cannot be sent. Deliberately not cases: `update_settings` (it writes the user's or
/// the project's settings files) and `mcp_set_servers`; and an allow never echoes a
/// permission suggestion whose destination is not `session`.
enum ClaudeOutbound: Sendable, Equatable {
    case initialize, interrupt, setModel(String), setPermissionMode(String), applyFlagSettings(effort: String)
    /// `nil` resets thinking to the model's default.
    case setMaxThinkingTokens(Int?)
    /// A prompt, with the `uuid` Octopod chose; `command_lifecycle` reports it by that uuid.
    case user(uuid: UUID, text: String, images: [ClaudeImage]), cancelAsyncMessage(UUID)
    /// The answer to the CLI's `can_use_tool` `requestId`. `sessionSuggestions` is filtered:
    /// only entries whose destination is `session`, and none that sets the mode to bypass, are
    /// sent, as `updatedPermissions`.
    case allow(requestId: String, updatedInput: JSONValue?, sessionSuggestions: [JSONValue])
    case deny(requestId: String, message: String)
    case fileSuggestions(String), mcpStatus, mcpReconnect(String), mcpToggle(String, Bool), getContextUsage, getUsage
    /// Starts the OAuth sign-in of MCP server `serverName`, with the CLI's own localhost
    /// callback: the answer carries the page to open (`ClaudeReplies.signIn`).
    case mcpAuthenticate(String)
    case getSessionCost, rewindFiles(userMessageId: String, dryRun: Bool), renameSession(String), stopTask(String)
    case getTaskOutput(String), listPermissionRules, getHooksListing, getSettings, reloadPlugins, reloadSkills
    /// The answer to the CLI's `elicitation` `requestId`: accept with the form's content, or decline.
    case elicitationResult(requestId: String, accepted: Bool, content: JSONValue?)
    /// Refuses a request of the CLI's that Octopod does not handle, with an error: the CLI
    /// stops waiting, and nothing is allowed.
    case refuse(requestId: String)

    /// The error text of `refuse`: Octopod's own words.
    static let refusalText = "Octopod does not handle this request."

    /// One JSON line without its newline. `requestId` is the id of a control request Octopod
    /// sends; a user line and an answer to the CLI's own request ignore it.
    func line(requestId: String) -> Data {
        Data(ClaudeJSONWriter.text(message(requestId: requestId)).utf8)
    }

    /// What makes a write of this message the same write when it is repeated.
    enum WriteKey: Equatable {
        /// A message of the user's, by the id Octopod chose for it.
        case message(UUID)
        /// The answer to the CLI's request with this id.
        case answer(to: String)
        /// A control request of Octopod's, by its own request id.
        case request(String)
    }

    /// `requestId` is the id of a control request Octopod sends, as for `line(requestId:)`.
    func writeKey(requestId: String) -> WriteKey {
        switch (self, parts) {
        case (.user(let uuid, _, _), _): .message(uuid)
        case (_, .answer(_, let id, _)), (_, .refusal(let id)): .answer(to: id)
        default: .request(requestId)
        }
    }

    /// What logs name the message by: never its content.
    var name: String {
        switch parts {
        case .request(let subtype, _): subtype
        case .user: "user"
        case .answer(let name, _, _): name
        case .refusal: "refuse"
        }
    }

    private func message(requestId: String) -> JSONValue {
        switch parts {
        case .request(let subtype, let fields):
            .object([
                "type": .string("control_request"), "request_id": .string(requestId),
                "request": .object(Self.withSubtype(subtype, fields)),
            ])
        case .user(let message): message
        case .answer(_, let id, let body): Self.answer(id, body)
        case .refusal(let id):
            .object([
                "type": .string("control_response"),
                "response": .object([
                    "subtype": .string("error"), "request_id": .string(id), "error": .string(Self.refusalText),
                ]),
            ])
        }
    }

    /// What a case is on the wire: a control request of Octopod's (subtype and fields), a user
    /// line, the answer to one of the CLI's requests, or the refusal of one.
    private enum Parts {
        case request(subtype: String, fields: [String: JSONValue])
        case user(JSONValue)
        case answer(name: String, requestId: String, body: [String: JSONValue])
        case refusal(requestId: String)
    }

    /// One exhaustive switch, so a new case cannot fall into another's subtype.
    private var parts: Parts {
        switch self {
        case .initialize: .request(subtype: "initialize", fields: [:])
        case .interrupt: .request(subtype: "interrupt", fields: [:])
        case .setModel(let model): .request(subtype: "set_model", fields: ["model": .string(model)])
        case .setPermissionMode(let mode): .request(subtype: "set_permission_mode", fields: ["mode": .string(mode)])
        case .applyFlagSettings(let effort):
            .request(subtype: "apply_flag_settings", fields: ["settings": .object(["effortLevel": .string(effort)])])
        case .setMaxThinkingTokens(let tokens):
            .request(subtype: "set_max_thinking_tokens", fields: ["max_thinking_tokens": Self.number(tokens)])
        case .user(let uuid, let text, let images): .user(Self.userMessage(uuid: uuid, text: text, images: images))
        case .cancelAsyncMessage(let uuid):
            .request(subtype: "cancel_async_message", fields: ["message_uuid": .string(uuid.uuidString.lowercased())])
        case .allow(let id, let input, let suggestions):
            .answer(name: "allow", requestId: id, body: Self.allowBody(input: input, suggestions: suggestions))
        case .deny(let id, let message):
            .answer(name: "deny", requestId: id, body: ["behavior": .string("deny"), "message": .string(message)])
        case .fileSuggestions(let query): .request(subtype: "file_suggestions", fields: ["query": .string(query)])
        case .mcpStatus: .request(subtype: "mcp_status", fields: [:])
        case .mcpReconnect(let server): .request(subtype: "mcp_reconnect", fields: ["serverName": .string(server)])
        case .mcpToggle(let server, let enabled):
            .request(subtype: "mcp_toggle", fields: ["serverName": .string(server), "enabled": .bool(enabled)])
        case .mcpAuthenticate(let server): .request(subtype: "mcp_authenticate", fields: ["serverName": .string(server)])
        case .getContextUsage: .request(subtype: "get_context_usage", fields: [:])
        case .getUsage: .request(subtype: "get_usage", fields: [:])
        case .getSessionCost: .request(subtype: "get_session_cost", fields: [:])
        case .rewindFiles(let id, let dryRun):
            .request(subtype: "rewind_files", fields: ["user_message_id": .string(id), "dry_run": .bool(dryRun)])
        case .renameSession(let title):
            .request(subtype: "rename_session", fields: ["title": .string(title), "source": .string("host")])
        case .stopTask(let id): .request(subtype: "stop_task", fields: ["task_id": .string(id)])
        case .getTaskOutput(let id): .request(subtype: "get_task_output", fields: ["task_id": .string(id)])
        case .listPermissionRules: .request(subtype: "list_permission_rules", fields: [:])
        case .getHooksListing: .request(subtype: "get_hooks_listing", fields: [:])
        case .getSettings: .request(subtype: "get_settings", fields: [:])
        case .reloadPlugins: .request(subtype: "reload_plugins", fields: [:])
        case .reloadSkills: .request(subtype: "reload_skills", fields: [:])
        case .elicitationResult(let id, let accepted, let content):
            .answer(name: "elicitation_result", requestId: id, body: Self.elicitationBody(accepted: accepted, content: content))
        case .refuse(let id): .refusal(requestId: id)
        }
    }

    /// The fields with `subtype` set; a field named `subtype` cannot replace it.
    private static func withSubtype(_ subtype: String, _ fields: [String: JSONValue]) -> [String: JSONValue] {
        var request = fields
        request["subtype"] = .string(subtype)
        return request
    }

    private static func number(_ value: Int?) -> JSONValue {
        guard let value else { return .null }
        return .number(Double(value))
    }

    /// A decline never carries content.
    private static func elicitationBody(accepted: Bool, content: JSONValue?) -> [String: JSONValue] {
        guard accepted else { return ["action": .string("decline")] }
        var body: [String: JSONValue] = ["action": .string("accept")]
        if let content { body["content"] = content }
        return body
    }

    private static func userMessage(uuid: UUID, text: String, images: [ClaudeImage]) -> JSONValue {
        let imageBlocks = images.map { image in
            JSONValue.object([
                "type": .string("image"),
                "source": .object([
                    "type": .string("base64"), "media_type": .string(image.mediaType), "data": .string(image.base64),
                ]),
            ])
        }
        let content: JSONValue = images.isEmpty
            ? .string(text) : .array(imageBlocks + [.object(["type": .string("text"), "text": .string(text)])])
        return .object([
            "type": .string("user"), "uuid": .string(uuid.uuidString.lowercased()), "parent_tool_use_id": .null,
            "message": .object(["role": .string("user"), "content": content]),
        ])
    }

    private static func allowBody(input: JSONValue?, suggestions: [JSONValue]) -> [String: JSONValue] {
        var body: [String: JSONValue] = ["behavior": .string("allow")]
        if let input { body["updatedInput"] = input }
        let session = suggestions.filter(isEchoable)
        if !session.isEmpty { body["updatedPermissions"] = .array(session) }
        return body
    }

    /// A suggestion that adds rules for this session only. That is what "for this session"
    /// says on the card. Any other kind (a mode switch, more folders, removed rules) would
    /// change something the card does not show, and never goes back.
    static func isEchoable(_ suggestion: JSONValue) -> Bool {
        suggestion["destination"] == .string("session") && suggestion["type"] == .string("addRules")
    }

    /// The members a session suggestion and each of its rules may have. One with any other
    /// would add something the card cannot say.
    private static let suggestionMembers: Set<String> = ["type", "destination", "behavior", "rules"]
    private static let ruleMembers: Set<String> = ["toolName", "ruleContent"]
    /// The most rules one request's suggestions may add and still be offered.
    static let maxSessionRules = 8

    /// What "for this session" would add, as the card shows it: every rule of every
    /// suggestion that would go back (`isEchoable`), as `Tool(content)` or `Tool`, comma
    /// separated. `nil` when nothing would go back, and when any of it cannot be said
    /// exactly: a suggestion that does not allow, has a member this does not know, has no
    /// rules or too many, or a rule that is not a tool name with an optional text. The
    /// session is then not offered, so nothing unseen is ever echoed.
    static func sessionRule(_ suggestions: [JSONValue]) -> String? {
        let echoed = suggestions.filter(isEchoable)
        var rules: [String] = []
        for suggestion in echoed {
            guard case .object(let members) = suggestion, members.keys.allSatisfy(suggestionMembers.contains),
                  members["behavior"] == .string("allow"), case .array(let listed)? = members["rules"], !listed.isEmpty
            else { return nil }
            for rule in listed {
                guard case .object(let fields) = rule, fields.keys.allSatisfy(ruleMembers.contains),
                      let tool = fields["toolName"]?.stringValue, !tool.isEmpty
                else { return nil }
                switch fields["ruleContent"] {
                case nil: rules.append(tool)
                case .string(let content)?: rules.append(tool + "(" + content + ")")
                default: return nil
                }
            }
        }
        return rules.isEmpty || rules.count > maxSessionRules ? nil : rules.joined(separator: ", ")
    }

    private static func answer(_ requestId: String, _ body: [String: JSONValue]) -> JSONValue {
        .object([
            "type": .string("control_response"),
            "response": .object([
                "subtype": .string("success"), "request_id": .string(requestId), "response": .object(body),
            ]),
        ])
    }
}

/// Writes a `JSONValue` as one line of JSON: keys sorted, every control character escaped (so
/// the line never holds a newline), and a number that JSON cannot hold (NaN, infinity) as
/// `null`. It cannot fail.
enum ClaudeJSONWriter {
    /// Whole numbers below this are written without a fraction.
    static let maxExactInteger = 9_007_199_254_740_992.0

    static func text(_ value: JSONValue) -> String {
        var output = ""
        write(value, into: &output)
        return output
    }

    private static func write(_ value: JSONValue, into output: inout String) {
        switch value {
        case .null: output += "null"
        case .bool(let flag): output += flag ? "true" : "false"
        case .number(let number): output += numberText(number)
        case .string(let string): writeString(string, into: &output)
        case .array(let items):
            output += "["
            for (index, item) in items.enumerated() {
                if index > 0 { output += "," }
                write(item, into: &output)
            }
            output += "]"
        case .object(let members):
            output += "{"
            for (index, member) in members.sorted(by: { $0.key < $1.key }).enumerated() {
                if index > 0 { output += "," }
                writeString(member.key, into: &output)
                output += ":"
                write(member.value, into: &output)
            }
            output += "}"
        }
    }

    private static func numberText(_ number: Double) -> String {
        guard number.isFinite else { return "null" }
        if number == number.rounded(), abs(number) < maxExactInteger { return String(Int64(number)) }
        return String(describing: number)
    }

    private static func writeString(_ string: String, into output: inout String) {
        output += "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case "\n": output += "\\n"
            case "\r": output += "\\r"
            case "\t": output += "\\t"
            case "\u{8}": output += "\\b"
            case "\u{C}": output += "\\f"
            case _ where scalar.value < 0x20:
                output += "\\u00" + (scalar.value < 0x10 ? "0" : "") + String(scalar.value, radix: 16)
            default: output.unicodeScalars.append(scalar)
            }
        }
        output += "\""
    }
}

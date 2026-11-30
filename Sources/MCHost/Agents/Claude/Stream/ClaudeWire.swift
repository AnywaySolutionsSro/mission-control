import Foundation
import MCProtocol

/// One line `claude -p --output-format stream-json` wrote (spec §4.2).
///
/// Every line is untrusted. `decode` never throws: a line that is not a JSON object with a
/// string `type` is `nil` (dropped), a type Octopod does not read, or a known type without the
/// fields it needs, is `unknown(type:)` (skipped and counted). Ids are kept only when they
/// pass `ClaudeWireRead.identifier`; free text is kept as the agent wrote it and is bounded and
/// sanitized by the mapper before it reaches a `TimelineItem`.
enum ClaudeInbound: Sendable, Equatable {
    case systemInit(ClaudeInit), assistant(ClaudeMessage), user(ClaudeMessage), streamEvent(ClaudeStreamEvent)
    case result(ClaudeResult), controlRequest(id: String, ClaudeControlRequest)
    case controlResponse(id: String, Result<JSONValue, ClaudeControlError>)
    case controlCancel(id: String), commandLifecycle(uuid: UUID, state: String), rateLimit(ClaudeRateLimit)
    /// Any other `system` line (`status`, `task_*`, `compact_boundary`, …) with its whole body.
    case system(subtype: String, JSONValue)
    case authStatus(isAuthenticating: Bool, error: String?)
    /// A type Octopod does not read, or a known one it could not. `invalid` when the type
    /// itself is not a short identifier.
    case unknown(type: String)

    /// The transport drops longer lines; this is the same bound again, in case it did not.
    static let maxLineBytes = 8 * 1_024 * 1_024

    /// `nil`: longer than `maxLineBytes`, not JSON, not an object, or no string `type`.
    static func decode(_ line: Data) -> ClaudeInbound? {
        guard line.count <= maxLineBytes, let value = try? JSONDecoder().decode(JSONValue.self, from: line),
              case .object = value, let type = value["type"]?.stringValue
        else { return nil }
        guard let name = ClaudeWireRead.identifier(.string(type), maxBytes: ClaudeWireRead.maxTypeBytes) else {
            return .unknown(type: ClaudeWireRead.invalid)
        }
        return decode(type: name, value) ?? .unknown(type: name)
    }

    private static func decode(type: String, _ value: JSONValue) -> ClaudeInbound? {
        switch type {
        case "system": decodeSystem(value)
        case "assistant": ClaudeMessage(value).map(ClaudeInbound.assistant)
        case "user": ClaudeMessage(value).map(ClaudeInbound.user)
        case "stream_event": ClaudeStreamEvent(value).map(ClaudeInbound.streamEvent)
        case "result": ClaudeResult(value).map(ClaudeInbound.result)
        case "control_request": decodeControlRequest(value)
        case "control_response": decodeControlResponse(value)
        case "control_cancel_request": ClaudeWireRead.identifier(value["request_id"]).map { .controlCancel(id: $0) }
        case "command_lifecycle": decodeLifecycle(value)
        case "rate_limit_event": ClaudeRateLimit(value["rate_limit_info"]).map(ClaudeInbound.rateLimit)
        case "auth_status": decodeAuthStatus(value)
        default: nil
        }
    }

    private static func decodeSystem(_ value: JSONValue) -> ClaudeInbound? {
        guard let subtype = ClaudeWireRead.identifier(value["subtype"]) else { return nil }
        guard subtype == "init" else { return .system(subtype: subtype, value) }
        return ClaudeInit(value).map(ClaudeInbound.systemInit)
    }

    private static func decodeLifecycle(_ value: JSONValue) -> ClaudeInbound? {
        guard let text = value["command_uuid"]?.stringValue, let uuid = UUID(uuidString: text),
              let state = ClaudeWireRead.identifier(value["state"])
        else { return nil }
        return .commandLifecycle(uuid: uuid, state: state)
    }

    private static func decodeAuthStatus(_ value: JSONValue) -> ClaudeInbound? {
        guard case .bool(let authenticating) = value["isAuthenticating"] else { return nil }
        return .authStatus(isAuthenticating: authenticating, error: value["error"]?.stringValue)
    }

    /// The name logs count lines by: never the line's content.
    var kindName: String {
        switch self {
        case .systemInit: "systemInit"
        case .assistant: "assistant"
        case .user: "user"
        case .streamEvent: "streamEvent"
        case .result: "result"
        case .controlRequest: "controlRequest"
        case .controlResponse: "controlResponse"
        case .controlCancel: "controlCancel"
        case .commandLifecycle: "commandLifecycle"
        case .rateLimit: "rateLimit"
        case .system: "system"
        case .authStatus: "authStatus"
        case .unknown: "unknown"
        }
    }
}

/// An MCP server as `system/init` lists it.
struct ClaudeMcpServerState: Sendable, Equatable {
    let name: String
    /// `pending`, `connected`, `failed`, `needs-auth`, `disabled`, …
    let status: String
}

/// `system/init`: sent at the start of every turn (not once per process).
struct ClaudeInit: Sendable, Equatable {
    /// The conversation id: always a UUID (a line with any other id is not an init).
    let sessionId: String
    let model: String?
    let permissionMode: String?
    /// Must be `none`; anything else, or nothing, means an API key would be billed.
    let apiKeySource: String?
    let cwd: String?
    let version: String?
    let mcpServers: [ClaudeMcpServerState]
    let capabilities: [String]

    init?(_ value: JSONValue) {
        guard let sessionId = ClaudeWireRead.uuid(value["session_id"]) else { return nil }
        self.sessionId = sessionId
        model = ClaudeWireRead.short(value["model"])
        permissionMode = ClaudeWireRead.short(value["permissionMode"])
        apiKeySource = ClaudeWireRead.short(value["apiKeySource"])
        cwd = value["cwd"]?.stringValue
        version = ClaudeWireRead.short(value["claude_code_version"])
        mcpServers = ClaudeWireRead.list(value["mcp_servers"]) { server in
            guard let name = ClaudeWireRead.short(server["name"]), let status = ClaudeWireRead.short(server["status"])
            else { return nil }
            return ClaudeMcpServerState(name: name, status: status)
        }
        capabilities = ClaudeWireRead.list(value["capabilities"]) { ClaudeWireRead.identifier($0) }
    }
}

/// One content block of a message.
enum ClaudeBlock: Sendable, Equatable {
    case text(String), thinking(String)
    case toolUse(id: String, name: String, input: JSONValue)
    /// `content` is a string or an array of blocks, as the tool returned it.
    case toolResult(toolUseId: String, content: JSONValue, isError: Bool)
    case image
    /// A block Octopod does not read, or a known one without its fields.
    case other(type: String)

    init(_ value: JSONValue) {
        let type = ClaudeWireRead.identifier(value["type"]) ?? ClaudeWireRead.invalid
        self = Self.known(type: type, value) ?? .other(type: type)
    }

    private static func known(type: String, _ value: JSONValue) -> ClaudeBlock? {
        switch type {
        case "text": value["text"]?.stringValue.map(ClaudeBlock.text)
        case "thinking": value["thinking"]?.stringValue.map(ClaudeBlock.thinking)
        case "image": .image
        case "tool_use":
            ClaudeWireRead.identifier(value["id"]).flatMap { id in
                ClaudeWireRead.short(value["name"]).map { .toolUse(id: id, name: $0, input: value["input"] ?? .null) }
            }
        case "tool_result":
            ClaudeWireRead.identifier(value["tool_use_id"]).map { id in
                .toolResult(toolUseId: id, content: value["content"] ?? .null, isError: value["is_error"] == .bool(true))
            }
        default: nil
        }
    }
}

/// An `assistant` or `user` line. A user line's string content is one text block.
struct ClaudeMessage: Sendable, Equatable {
    let uuid: String?
    /// The API message id (`msg_…`), shared by the lines of one assistant message.
    let messageId: String?
    let model: String?
    /// Set when the message belongs to a subagent working for that tool call.
    let parentToolUseId: String?
    let content: [ClaudeBlock]
    /// Our own `user` line echoed back (`--replay-user-messages`).
    let isReplay: Bool
    let isSynthetic: Bool
    /// An assistant error such as `authentication_failed` or `rate_limit`.
    let error: String?
    /// A user line's structured tool output, per tool.
    let toolUseResult: JSONValue?

    init(
        uuid: String?, messageId: String?, model: String?, parentToolUseId: String?, content: [ClaudeBlock],
        isReplay: Bool, isSynthetic: Bool, error: String?, toolUseResult: JSONValue?
    ) {
        self.uuid = uuid
        self.messageId = messageId
        self.model = model
        self.parentToolUseId = parentToolUseId
        self.content = content
        self.isReplay = isReplay
        self.isSynthetic = isSynthetic
        self.error = error
        self.toolUseResult = toolUseResult
    }

    init?(_ value: JSONValue) {
        guard let message = value["message"], case .object = message else { return nil }
        let content: [ClaudeBlock] = if let text = message["content"]?.stringValue {
            [.text(text)]
        } else {
            ClaudeWireRead.list(message["content"]) { ClaudeBlock($0) }
        }
        self.init(
            uuid: ClaudeWireRead.identifier(value["uuid"]), messageId: ClaudeWireRead.identifier(message["id"]),
            model: ClaudeWireRead.short(message["model"]),
            parentToolUseId: ClaudeWireRead.identifier(value["parent_tool_use_id"]), content: content,
            isReplay: value["isReplay"] == .bool(true), isSynthetic: value["isSynthetic"] == .bool(true),
            error: ClaudeWireRead.short(value["error"]), toolUseResult: value["tool_use_result"])
    }
}

/// What a `content_block_delta` adds.
enum ClaudeDelta: Sendable, Equatable {
    case text(String), thinking(String), inputJSON(String), other(type: String)

    init(_ value: JSONValue) {
        let type = ClaudeWireRead.identifier(value["type"]) ?? ClaudeWireRead.invalid
        let known: ClaudeDelta? = switch type {
        case "text_delta": value["text"]?.stringValue.map(ClaudeDelta.text)
        case "thinking_delta": value["thinking"]?.stringValue.map(ClaudeDelta.thinking)
        case "input_json_delta": value["partial_json"]?.stringValue.map(ClaudeDelta.inputJSON)
        default: nil
        }
        self = known ?? .other(type: type)
    }
}

/// A `stream_event` line (`--include-partial-messages`): one raw API streaming event.
struct ClaudeStreamEvent: Sendable, Equatable {
    /// `message_start`, `content_block_start`, `content_block_delta`, `message_stop`, …
    let type: String
    let index: Int?
    let delta: ClaudeDelta?
    /// The block a `content_block_start` opens.
    let block: ClaudeBlock?
    let messageId: String?
    let parentToolUseId: String?
    let uuid: String?

    init(
        type: String, index: Int?, delta: ClaudeDelta?, block: ClaudeBlock?, messageId: String?,
        parentToolUseId: String?, uuid: String?
    ) {
        self.type = type
        self.index = index
        self.delta = delta
        self.block = block
        self.messageId = messageId
        self.parentToolUseId = parentToolUseId
        self.uuid = uuid
    }

    init?(_ value: JSONValue) {
        guard let event = value["event"], let type = ClaudeWireRead.identifier(event["type"]) else { return nil }
        self.init(
            type: type, index: ClaudeWireRead.integer(event["index"]), delta: event["delta"].map(ClaudeDelta.init),
            block: event["content_block"].map(ClaudeBlock.init),
            messageId: ClaudeWireRead.identifier(value["api_message_id"]) ?? ClaudeWireRead.identifier(event["message"]?["id"]),
            parentToolUseId: ClaudeWireRead.identifier(value["parent_tool_use_id"]),
            uuid: ClaudeWireRead.identifier(value["uuid"]))
    }
}

/// One model's totals in a `result`.
struct ClaudeModelUsage: Sendable, Equatable {
    let model: String
    let inputTokens: Int
    let outputTokens: Int
    let cacheReadInputTokens: Int
    let cacheCreationInputTokens: Int
    let contextWindow: Int?
}

/// A `result` line: the end of a turn.
struct ClaudeResult: Sendable, Equatable {
    /// `success`, `error_during_execution`, `error_max_turns`, …
    let subtype: String
    let isError: Bool
    /// A UUID, or `nil`.
    let sessionId: String?
    /// The final text; the agent's.
    let text: String?
    /// A list-price estimate; not billed on a subscription.
    let totalCostUSD: Double?
    let stopReason: String?
    let terminalReason: String?
    let modelUsage: [ClaudeModelUsage]
    let permissionDenials: Int
    /// The tokens the turn's last request held (`usage.iterations`' last entry: input, cached
    /// input and output), or else those its first request sent (`first_request_input_tokens`):
    /// what fills the context window now. Nil when the line reports neither.
    let contextTokens: Double?

    init?(_ value: JSONValue) {
        guard let subtype = ClaudeWireRead.identifier(value["subtype"]) else { return nil }
        self.subtype = subtype
        isError = value["is_error"] == .bool(true)
        sessionId = ClaudeWireRead.uuid(value["session_id"])
        text = value["result"]?.stringValue
        totalCostUSD = ClaudeWireRead.number(value["total_cost_usd"])
        stopReason = ClaudeWireRead.short(value["stop_reason"])
        terminalReason = ClaudeWireRead.short(value["terminal_reason"])
        modelUsage = Self.usage(value["modelUsage"])
        permissionDenials = ClaudeWireRead.list(value["permission_denials"]) { $0 }.count
        contextTokens = Self.lastRequest(value["usage"]?["iterations"]) ?? Self.tokens(value["first_request_input_tokens"])
    }

    static let requestTokenKeys = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens"]

    /// The sum of the last iteration's token counts. Nil when there is no iteration, or it
    /// carries a count that is not a whole number of zero or more.
    private static func lastRequest(_ iterations: JSONValue?) -> Double? {
        guard case .array(let requests) = iterations, let last = requests.last else { return nil }
        let counts = requestTokenKeys.map { tokens(last[$0] ?? .number(0)) }
        return counts.contains(nil) ? nil : counts.compactMap { $0 }.reduce(0, +)
    }

    /// A whole number of tokens, zero or more, as a `Double`: a sum of them cannot overflow.
    private static func tokens(_ value: JSONValue?) -> Double? {
        ClaudeWireRead.integer(value).flatMap { $0 >= 0 ? Double($0) : nil }
    }

    private static func usage(_ value: JSONValue?) -> [ClaudeModelUsage] {
        guard case .object(let models) = value else { return [] }
        return models.keys.sorted().prefix(ClaudeWireRead.maxItems).compactMap { name in
            guard let model = ClaudeWireRead.short(.string(name)), let usage = models[name], case .object = usage
            else { return nil }
            func count(_ key: String) -> Int { ClaudeWireRead.integer(usage[key]) ?? 0 }
            return ClaudeModelUsage(
                model: model, inputTokens: count("inputTokens"), outputTokens: count("outputTokens"),
                cacheReadInputTokens: count("cacheReadInputTokens"),
                cacheCreationInputTokens: count("cacheCreationInputTokens"),
                contextWindow: ClaudeWireRead.integer(usage["contextWindow"]))
        }
    }
}

/// A `rate_limit_event`: one subscription window's state.
struct ClaudeRateLimit: Sendable, Equatable {
    /// `allowed`, `allowed_warning`, `rejected`.
    let status: String
    /// `five_hour`, `seven_day`, …
    let kind: String?
    /// 0...1.
    let utilization: Double?
    let resetsAt: Date?
    let isUsingOverage: Bool
    /// `unifiedWindows`: every window Claude reports with this event, by name
    /// (`ClaudeWindows`), as it came; read by `ClaudeUsage.limits`.
    let unifiedWindows: JSONValue?

    init(
        status: String, kind: String?, utilization: Double?, resetsAt: Date?, isUsingOverage: Bool,
        unifiedWindows: JSONValue? = nil
    ) {
        self.status = status
        self.kind = kind
        self.utilization = utilization
        self.resetsAt = resetsAt
        self.isUsingOverage = isUsingOverage
        self.unifiedWindows = unifiedWindows
    }

    init?(_ value: JSONValue?) {
        guard let value, let status = ClaudeWireRead.identifier(value["status"]) else { return nil }
        self.init(
            status: status, kind: ClaudeWireRead.identifier(value["rateLimitType"]),
            utilization: ClaudeWireRead.number(value["utilization"]),
            resetsAt: ClaudeWireRead.number(value["resetsAt"]).map(Date.init(timeIntervalSince1970:)),
            isUsingOverage: value["isUsingOverage"] == .bool(true), unifiedWindows: value["unifiedWindows"])
    }
}

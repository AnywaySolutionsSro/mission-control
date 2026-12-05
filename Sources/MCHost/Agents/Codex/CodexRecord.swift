import MCProtocol

/// One rollout line: `{timestamp, type, payload}`. Only the fields the timeline needs are
/// decoded; everything else in the line is ignored.
struct CodexLine: Decodable {
    let timestamp: String?
    let type: String
    let payload: CodexPayload?
}

/// The payload of `session_meta` and `event_msg` records.
struct CodexPayload: Decodable {
    let type: String?
    let turnId: String?
    let item: CodexItem?
    let startedAtMs: Double?
    let completedAtMs: Double?
    /// Legacy `event_msg/user_message` and `event_msg/agent_message` text.
    let message: String?
    /// `session_meta`: `legacy` (text events only) or `paginated` (typed items).
    let historyMode: String?

    enum CodingKeys: String, CodingKey {
        case type, item, message
        case turnId = "turn_id"
        case startedAtMs = "started_at_ms"
        case completedAtMs = "completed_at_ms"
        case historyMode = "history_mode"
    }
}

/// `item_completed.item`: one typed thread item. Which fields are set depends on `type`.
struct CodexItem: Decodable {
    let type: String
    let id: String?
    let status: String?
    let duration: JSONValue?
    // UserMessage, AgentMessage
    let content: [CodexContentPart]?
    // CommandExecution
    let command: JSONValue?
    let aggregatedOutput: String?
    let exitCode: Int?
    // FileChange
    let changes: [String: CodexFileChange]?
    // McpToolCall
    let server: String?
    let tool: String?
    let arguments: JSONValue?
    let result: JSONValue?
    // Extension (web.search), WebSearch
    let kind: String?
    let query: String?
    let action: JSONValue?
    let results: JSONValue?

    enum CodingKeys: String, CodingKey {
        case type, id, status, duration, content, command, changes
        case server, tool, arguments, result, kind, query, action, results
        case aggregatedOutput = "aggregated_output"
        case exitCode = "exit_code"
    }
}

struct CodexContentPart: Decodable {
    let text: String?
}

/// One path of a `FileChange`: `{type: add, content}`, `{type: update, unified_diff,
/// move_path}` or `{type: delete}`.
struct CodexFileChange: Decodable {
    let type: String?
    let content: String?
    let unifiedDiff: String?
    let movePath: String?

    enum CodingKeys: String, CodingKey {
        case type, content
        case unifiedDiff = "unified_diff"
        case movePath = "move_path"
    }
}

import Foundation
import MCProtocol

/// A `ThreadItem` (`item/started`, `item/completed`, `thread/turns/list`). The fields are the
/// agent's text, untrusted: the mapper sanitizes and bounds them before they are shown.
enum CodexThreadItem: Sendable, Equatable {
    case userMessage(CodexUserMessage), agentMessage(CodexAgentMessage), commandExecution(CodexCommandExecution)
    case fileChange(CodexFileChangeItem), mcpToolCall(CodexMcpToolCall), webSearch(CodexWebSearch), plan(id: String, text: String)
    case collabAgentToolCall(CodexCollabAgentCall), subAgentActivity(CodexSubAgentActivity), contextCompaction(id: String)
    case reviewMode(id: String, entered: Bool, text: String), imageView(id: String, path: String)
    /// A type Octopod does not show (`reasoning`, `hookPrompt`, a newer one): skipped, not fatal.
    case unknown(type: String, id: String?)

    var id: String? {
        switch self {
        case .userMessage(let item): item.id
        case .agentMessage(let item): item.id
        case .commandExecution(let item): item.id
        case .fileChange(let item): item.id
        case .mcpToolCall(let item): item.id
        case .webSearch(let item): item.id
        case .collabAgentToolCall(let item): item.id
        case .subAgentActivity(let item): item.id
        case .plan(let id, _), .contextCompaction(let id), .reviewMode(let id, _, _), .imageView(let id, _): id
        case .unknown(_, let id): id
        }
    }

    /// Nil without a `type`, or for a known type that lacks its id or a required field.
    static func decode(_ value: JSONValue) -> CodexThreadItem? {
        guard let type = WireField.string(value, "type") else { return nil }
        guard let decode = decoders[type] else { return .unknown(type: type, id: WireField.string(value, "id")) }
        guard let id = WireField.id(value, "id") else { return nil }
        return decode(id, value)
    }

    private static let decoders: [String: @Sendable (String, JSONValue) -> CodexThreadItem?] = [
        "userMessage": { id, value in
            WireField.array(value, "content").map {
                .userMessage(CodexUserMessage(id: id, content: $0.compactMap(CodexInput.decode), clientId: WireField.string(value, "clientId")))
            }
        },
        "agentMessage": { id, value in
            WireField.string(value, "text").map { .agentMessage(CodexAgentMessage(id: id, text: $0, phase: WireField.string(value, "phase"))) }
        },
        "commandExecution": { id, value in CodexCommandExecution.decode(id: id, value).map(CodexThreadItem.commandExecution) },
        "fileChange": { id, value in CodexFileChangeItem.decode(id: id, value).map(CodexThreadItem.fileChange) },
        "mcpToolCall": { id, value in CodexMcpToolCall.decode(id: id, value).map(CodexThreadItem.mcpToolCall) },
        "webSearch": { id, value in
            WireField.string(value, "query").map {
                .webSearch(CodexWebSearch(id: id, query: $0, action: WireField.string(value["action"], "type")))
            }
        },
        "plan": { id, value in WireField.string(value, "text").map { .plan(id: id, text: $0) } },
        "collabAgentToolCall": { id, value in CodexCollabAgentCall.decode(id: id, value).map(CodexThreadItem.collabAgentToolCall) },
        "subAgentActivity": { id, value in CodexSubAgentActivity.decode(id: id, value).map(CodexThreadItem.subAgentActivity) },
        "contextCompaction": { id, _ in .contextCompaction(id: id) },
        "enteredReviewMode": { id, value in WireField.string(value, "review").map { .reviewMode(id: id, entered: true, text: $0) } },
        "exitedReviewMode": { id, value in WireField.string(value, "review").map { .reviewMode(id: id, entered: false, text: $0) } },
        "imageView": { id, value in WireField.string(value, "path").map { .imageView(id: id, path: $0) } },
    ]
}

struct CodexUserMessage: Sendable, Equatable {
    let id: String
    let content: [CodexInput]
    /// The `clientUserMessageId` Octopod sent with the turn, when it was ours.
    let clientId: String?
}

struct CodexAgentMessage: Sendable, Equatable {
    let id: String
    let text: String
    /// `commentary` or `final_answer`.
    let phase: String?
}

struct CodexCommandExecution: Sendable, Equatable {
    let id: String
    let command: String
    let cwd: String?
    let status: CodexItemStatus
    let aggregatedOutput: String?
    let exitCode: Int?
    let durationMs: Int?
    let processId: String?

    static func decode(id: String, _ value: JSONValue) -> CodexCommandExecution? {
        guard let command = WireField.string(value, "command"), let status = CodexItemStatus.decode(value["status"]) else { return nil }
        return CodexCommandExecution(
            id: id, command: command, cwd: WireField.string(value, "cwd"), status: status,
            aggregatedOutput: WireField.string(value, "aggregatedOutput"), exitCode: WireField.int(value, "exitCode"),
            durationMs: WireField.int(value, "durationMs"), processId: WireField.string(value, "processId"))
    }
}

/// How a patch touches one file.
enum CodexPatchKind: Sendable, Equatable {
    case add, delete, update(movePath: String?), unknown
}

struct CodexFileUpdate: Sendable, Equatable {
    let path: String
    let kind: CodexPatchKind
    let diff: String
}

struct CodexFileChangeItem: Sendable, Equatable {
    let id: String
    let changes: [CodexFileUpdate]
    let status: CodexItemStatus

    static func decode(id: String, _ value: JSONValue) -> CodexFileChangeItem? {
        guard let changes = WireField.array(value, "changes"), let status = CodexItemStatus.decode(value["status"]) else { return nil }
        return CodexFileChangeItem(id: id, changes: changes.compactMap(update), status: status)
    }

    /// A change without a path is left out; one of an unknown kind is kept as `.unknown`.
    private static func update(_ value: JSONValue) -> CodexFileUpdate? {
        guard let path = WireField.string(value, "path") else { return nil }
        let kind: CodexPatchKind =
            switch WireField.string(value["kind"], "type") {
            case "add": .add
            case "delete": .delete
            case "update": .update(movePath: WireField.string(value["kind"], "move_path"))
            default: .unknown
            }
        return CodexFileUpdate(path: path, kind: kind, diff: WireField.string(value, "diff") ?? "")
    }
}

struct CodexMcpToolCall: Sendable, Equatable {
    let id: String
    let server: String
    let tool: String
    let status: CodexItemStatus
    let arguments: JSONValue
    let result: JSONValue?
    /// `error.message`.
    let error: String?
    let durationMs: Int?

    static func decode(id: String, _ value: JSONValue) -> CodexMcpToolCall? {
        guard let server = WireField.string(value, "server"), let tool = WireField.string(value, "tool"),
              let status = CodexItemStatus.decode(value["status"])
        else { return nil }
        return CodexMcpToolCall(
            id: id, server: server, tool: tool, status: status, arguments: value["arguments"] ?? .null,
            result: WireField.value(value, "result"), error: WireField.string(value["error"], "message"),
            durationMs: WireField.int(value, "durationMs"))
    }
}

struct CodexWebSearch: Sendable, Equatable {
    let id: String
    let query: String
    /// `action.type`: `search`, `openPage`, `findInPage`, `other`.
    let action: String?
}

/// A call to Codex's own subagent tools (`spawnAgent`, `wait`, …).
struct CodexCollabAgentCall: Sendable, Equatable {
    let id: String
    let tool: String
    let status: CodexItemStatus
    let senderThreadId: String
    let receiverThreadIds: [String]
    let prompt: String?
    let model: String?

    static func decode(id: String, _ value: JSONValue) -> CodexCollabAgentCall? {
        guard let tool = WireField.string(value, "tool"), let status = CodexItemStatus.decode(value["status"]),
              let sender = WireField.string(value, "senderThreadId")
        else { return nil }
        let receivers = (WireField.array(value, "receiverThreadIds") ?? []).compactMap { $0.stringValue.flatMap(WireField.boundedId) }
        return CodexCollabAgentCall(
            id: id, tool: tool, status: status, senderThreadId: sender, receiverThreadIds: receivers,
            prompt: WireField.string(value, "prompt"), model: WireField.string(value, "model"))
    }
}

struct CodexSubAgentActivity: Sendable, Equatable {
    let id: String
    let agentPath: String
    let agentThreadId: String
    let kind: String
    let model: String?

    static func decode(id: String, _ value: JSONValue) -> CodexSubAgentActivity? {
        guard let path = WireField.string(value, "agentPath"), let thread = WireField.string(value, "agentThreadId"),
              let kind = WireField.string(value, "kind")
        else { return nil }
        return CodexSubAgentActivity(id: id, agentPath: path, agentThreadId: thread, kind: kind, model: WireField.string(value, "model"))
    }
}

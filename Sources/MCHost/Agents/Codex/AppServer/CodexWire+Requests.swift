import Foundation
import MCProtocol

/// What app-server asks Octopod (a server→client request). Five kinds go to the user; every
/// other method, and any of the five that is malformed, is `unsupported` and is answered
/// without the user and without allowing anything (spec §4.3).
enum CodexServerRequest: Sendable, Equatable {
    case commandApproval(CodexCommandApproval), fileChangeApproval(CodexFileChangeApproval), elicitation(CodexElicitation)
    case userInput(CodexUserInputRequest), permissionsApproval(CodexPermissionsApproval), unsupported(method: String)

    static func decode(method: String, params: JSONValue) -> CodexServerRequest {
        let request: CodexServerRequest? =
            switch method {
            case "item/commandExecution/requestApproval": CodexCommandApproval.decode(params).map(CodexServerRequest.commandApproval)
            case "item/fileChange/requestApproval": CodexFileChangeApproval.decode(params).map(CodexServerRequest.fileChangeApproval)
            case "mcpServer/elicitation/request": CodexElicitation.decode(params).map(CodexServerRequest.elicitation)
            case "item/tool/requestUserInput": CodexUserInputRequest.decode(params).map(CodexServerRequest.userInput)
            case "item/permissions/requestApproval": CodexPermissionsApproval.decode(params).map(CodexServerRequest.permissionsApproval)
            default: nil
            }
        return request ?? .unsupported(method: method)
    }
}

/// The decisions Octopod can send for a command or a patch. The amendment decisions
/// (`acceptWithExecpolicyAmendment`, `applyNetworkPolicyAmendment`) persist rules in
/// `~/.codex`, so they are not cases (spec §7.2).
enum CodexApprovalDecision: String, Sendable, Equatable, CaseIterable {
    case accept, acceptForSession, decline, cancel

    /// The request's result: `{"decision": …}`.
    var result: JSONValue { .object(["decision": .string(rawValue)]) }
}

/// The ids every item-bound request carries.
private struct ItemRef {
    let threadId: String
    let turnId: String
    let itemId: String

    init?(_ value: JSONValue) {
        guard let thread = WireField.id(value, "threadId"), let turn = WireField.id(value, "turnId"),
              let item = WireField.id(value, "itemId")
        else { return nil }
        (threadId, turnId, itemId) = (thread, turn, item)
    }
}

struct CodexCommandApproval: Sendable, Equatable {
    let threadId: String
    let turnId: String
    let itemId: String
    let approvalId: String?
    let command: String?
    let cwd: String?
    let reason: String?
    /// The plain decisions Codex offers (amendments are dropped); nil when it does not say.
    let availableDecisions: [CodexApprovalDecision]?

    static func decode(_ value: JSONValue) -> CodexCommandApproval? {
        guard let ref = ItemRef(value) else { return nil }
        let decisions = WireField.array(value, "availableDecisions").map { list in
            list.compactMap { $0.stringValue.flatMap(CodexApprovalDecision.init(rawValue:)) }
        }
        return CodexCommandApproval(
            threadId: ref.threadId, turnId: ref.turnId, itemId: ref.itemId, approvalId: WireField.string(value, "approvalId"),
            command: WireField.string(value, "command"), cwd: WireField.string(value, "cwd"),
            reason: WireField.string(value, "reason"), availableDecisions: decisions)
    }
}

struct CodexFileChangeApproval: Sendable, Equatable {
    let threadId: String
    let turnId: String
    let itemId: String
    let reason: String?
    /// A folder the patch asks write access to for the rest of the session.
    let grantRoot: String?

    static func decode(_ value: JSONValue) -> CodexFileChangeApproval? {
        guard let ref = ItemRef(value) else { return nil }
        return CodexFileChangeApproval(
            threadId: ref.threadId, turnId: ref.turnId, itemId: ref.itemId, reason: WireField.string(value, "reason"),
            grantRoot: WireField.string(value, "grantRoot"))
    }
}

/// An MCP server's question, or a tool approval when `meta.codex_approval_kind` is `mcp_tool_call`.
struct CodexElicitation: Sendable, Equatable {
    let threadId: String
    let turnId: String?
    let serverName: String
    /// `form`, `url`, `openai/form`, `openai/userVerification`, …
    let mode: String
    let message: String
    let requestedSchema: JSONValue?
    let url: String?
    let elicitationId: String?
    let meta: JSONValue?

    static func decode(_ value: JSONValue) -> CodexElicitation? {
        guard let thread = WireField.id(value, "threadId"), let server = WireField.string(value, "serverName"),
              let mode = WireField.string(value, "mode"),
              let message = WireField.string(value, "message") ?? WireField.string(value, "description")
        else { return nil }
        return CodexElicitation(
            threadId: thread, turnId: WireField.string(value, "turnId"), serverName: server, mode: mode, message: message,
            requestedSchema: WireField.value(value, "requestedSchema"), url: WireField.string(value, "url"),
            elicitationId: WireField.string(value, "elicitationId"), meta: WireField.value(value, "_meta"))
    }
}

struct CodexQuestionOption: Sendable, Equatable {
    let label: String
    let description: String
}

struct CodexQuestion: Sendable, Equatable {
    let id: String
    let header: String
    let question: String
    /// Whether a free-text answer is allowed besides the options.
    let isOther: Bool
    /// The answer is passed to the agent and never stored or logged (spec §7.1).
    let isSecret: Bool
    let options: [CodexQuestionOption]

    static func decode(_ value: JSONValue) -> CodexQuestion? {
        guard let id = WireField.id(value, "id"), let header = WireField.string(value, "header"),
              let question = WireField.string(value, "question")
        else { return nil }
        let options = (WireField.array(value, "options") ?? []).compactMap { option -> CodexQuestionOption? in
            guard let label = WireField.string(option, "label"), let text = WireField.string(option, "description") else { return nil }
            return CodexQuestionOption(label: label, description: text)
        }
        return CodexQuestion(
            id: id, header: header, question: question, isOther: WireField.bool(value, "isOther") ?? false,
            isSecret: WireField.bool(value, "isSecret") ?? false, options: options)
    }
}

/// `request_user_input`. A request with no readable question is unsupported.
struct CodexUserInputRequest: Sendable, Equatable {
    let threadId: String
    let turnId: String
    let itemId: String
    let questions: [CodexQuestion]

    static func decode(_ value: JSONValue) -> CodexUserInputRequest? {
        guard let ref = ItemRef(value), let list = WireField.array(value, "questions") else { return nil }
        let questions = list.compactMap(CodexQuestion.decode)
        guard !questions.isEmpty else { return nil }
        return CodexUserInputRequest(threadId: ref.threadId, turnId: ref.turnId, itemId: ref.itemId, questions: questions)
    }
}

/// A request to widen the sandbox profile. Always escalated to the user.
struct CodexPermissionsApproval: Sendable, Equatable {
    let threadId: String
    let turnId: String
    let itemId: String
    let cwd: String
    let reason: String?
    let permissions: JSONValue

    static func decode(_ value: JSONValue) -> CodexPermissionsApproval? {
        guard let ref = ItemRef(value), let cwd = WireField.string(value, "cwd"),
              let permissions = WireField.value(value, "permissions")
        else { return nil }
        return CodexPermissionsApproval(
            threadId: ref.threadId, turnId: ref.turnId, itemId: ref.itemId, cwd: cwd, reason: WireField.string(value, "reason"),
            permissions: permissions)
    }
}

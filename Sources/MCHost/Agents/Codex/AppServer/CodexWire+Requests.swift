import Foundation
import MCProtocol

/// What app-server asks Octopod (a server→client request). Five kinds go to the user; every
/// other method, and any of the five that is malformed, is `unsupported`. The mapper answers
/// an unsupported request itself, with a JSON-RPC error or, for the legacy approvals, `denied`:
/// never with an allow (spec §4.3).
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

/// A command to run, or a network host to reach, that needs the user. It keeps everything that
/// widens what the command may do, so the card can show it and the broker can escalate it.
struct CodexCommandApproval: Sendable, Equatable {
    let threadId: String
    let turnId: String
    let itemId: String
    let approvalId: String?
    /// `command`, `writeStdin` or `humanCommand`; nil when the server does not say.
    let kind: String?
    let command: String?
    let cwd: String?
    let reason: String?
    /// File-system and network access asked for beyond the sandbox.
    let additionalPermissions: CodexAdditionalPermissions?
    /// The host a managed-network approval is about.
    let network: CodexNetworkContext?
    /// The plain decisions Codex offers (amendments are dropped); nil when it does not say.
    let availableDecisions: [CodexApprovalDecision]?

    /// Nil, so `unsupported`, when it names neither a command nor a host: an approval of
    /// nothing in particular is never shown as something to allow.
    static func decode(_ value: JSONValue) -> CodexCommandApproval? {
        let command = WireField.string(value, "command")
        let network = CodexNetworkContext.decode(value["networkApprovalContext"])
        guard let ref = ItemRef(value), command != nil || network != nil else { return nil }
        let decisions = WireField.array(value, "availableDecisions").map { list in
            list.compactMap { $0.stringValue.flatMap(CodexApprovalDecision.init(rawValue:)) }
        }
        return CodexCommandApproval(
            threadId: ref.threadId, turnId: ref.turnId, itemId: ref.itemId, approvalId: WireField.string(value, "approvalId"),
            kind: WireField.string(value, "kind"), command: command, cwd: WireField.string(value, "cwd"),
            reason: WireField.string(value, "reason"),
            additionalPermissions: CodexAdditionalPermissions.decode(value["additionalPermissions"]), network: network,
            availableDecisions: decisions)
    }
}

/// `additionalPermissions`: the file-system profile as sent (shown, never interpreted as a
/// grant) and whether network access is asked for.
struct CodexAdditionalPermissions: Sendable, Equatable {
    let fileSystem: JSONValue?
    let network: Bool?

    /// Nil when it is missing, null, or asks for nothing.
    static func decode(_ value: JSONValue?) -> CodexAdditionalPermissions? {
        let fileSystem = WireField.value(value, "fileSystem")
        let network = WireField.bool(value?["network"], "enabled")
        guard fileSystem != nil || network != nil else { return nil }
        return CodexAdditionalPermissions(fileSystem: fileSystem, network: network)
    }
}

/// `networkApprovalContext`: the host and its protocol (`http`, `https`, `socks5Tcp`, `socks5Udp`).
struct CodexNetworkContext: Sendable, Equatable {
    let host: String
    let networkProtocol: String

    static func decode(_ value: JSONValue?) -> CodexNetworkContext? {
        guard let host = WireField.string(value, "host"), !host.isEmpty,
              let networkProtocol = WireField.string(value, "protocol")
        else { return nil }
        return CodexNetworkContext(host: host, networkProtocol: networkProtocol)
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

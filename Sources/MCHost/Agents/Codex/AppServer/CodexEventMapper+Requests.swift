import Foundation
import MCProtocol

/// What app-server asks before it goes on, as `ApprovalRequest`s (spec §4.3, §5). Nothing
/// here allows anything: a request that cannot be read or shown in full is marked
/// unreadable, so it can only be denied, and a request that is not shown at all is answered
/// with an error or a decline (`takeReplies`).
extension CodexEventMapper {
    /// A request the user has not answered yet.
    struct OpenRequest: Sendable {
        let key: String
        let id: JSONRPCID
        let request: CodexServerRequest
        let turnId: String?
    }

    private struct Asked {
        let kind: ApprovalRequest.Kind
        let readable: Bool
        var toolUseId: String?
        var cwd: String?
        var offersSessionScope = false
        var alwaysEscalate = false
        var turnId: String?
    }

    /// What Codex's `acceptForSession` adds, as the card says it.
    static let sessionRule = "this exact command, without asking again"
    static let commandTool = "shell"
    static let networkTool = "network_access"
    static let patchTool = "apply_patch"
    static let permissionsTool = "permissions"
    static let plainCommandKind = "command"
    /// The kinds of command approval this version knows. Any other is not shown: declined.
    static let commandKinds: Set = [plainCommandKind, "writeStdin", "humanCommand"]
    static let mcpApprovalKind = "mcp_tool_call"
    static let unnamedServer = "MCP server"
    static let maxElicitationBytes = 4 << 10
    /// A request whose params are longer than this as JSON is refused, not kept.
    static let maxRequestBytes = 64 << 10
    static let maxQueuedReplies = 256
    static let stringIdPrefix = "s:"
    static let unsupportedCode = -32_601
    static let unsupportedMessage = "not supported by Octopod"
    private static let declined = CodexApprovalDecision.decline.result
    private static let denied = JSONValue.object(["decision": .string("denied")])
    /// What a request Octopod cannot show is answered with, when its method has a way to say
    /// no: the legacy approvals take `denied`, the others a decline. Never an allow.
    static let refusals: [String: JSONValue] = [
        "execCommandApproval": denied, "applyPatchApproval": denied,
        "item/commandExecution/requestApproval": declined, "item/fileChange/requestApproval": declined,
        "mcpServer/elicitation/request": .object(["action": .string("decline"), "content": .null, "_meta": .null]),
    ]

    // MARK: Requests

    /// A request app-server waits on. It is either shown to the user (one `approval`) or
    /// refused at once (a reply in `takeReplies`): never left unanswered, never allowed.
    /// Refused at once are a request Octopod does not support, one whose id cannot be shown,
    /// one past `maxOpenRequests`, and one whose payload is over `maxRequestBytes`. An id
    /// that is already open is refused too, and the request that was open under it is
    /// withdrawn: the refusal answers that id, so nothing is left to decide.
    mutating func requested(id: JSONRPCID, method: String, params: JSONValue) -> [AgentEvent] {
        let request = CodexServerRequest.decode(method: method, params: params)
        guard let key = Self.requestKey(id) else { return refuse(request, id: id) }
        guard !open.contains(where: { $0.key == key }) else {
            return refuse(request, id: id) + withdraw { $0.key == key }
        }
        guard open.count < Self.maxOpenRequests, CodexShown.json(params).utf8.count <= Self.maxRequestBytes,
              let asked = asked(request, params: params)
        else { return refuse(request, id: id) }
        open.append(OpenRequest(key: key, id: id, request: request, turnId: asked.turnId))
        return [.approval(ApprovalRequest(
            id: AgentRequestID(raw: key), kind: asked.kind, toolUseId: asked.toolUseId, cwd: asked.cwd,
            offersSessionScope: asked.readable && asked.offersSessionScope, alwaysEscalate: asked.alwaysEscalate,
            readable: asked.readable, sessionRule: asked.readable && asked.offersSessionScope ? Self.sessionRule : nil))]
    }

    /// What Octopod answers when it does not ask the user: `denied` for the legacy approvals,
    /// a decline where the request has one, else a JSON-RPC error. Never an allow. `map`
    /// queues this itself (`takeReplies`); the session does not call it for a request it mapped.
    func automaticReply(to request: CodexServerRequest, id: JSONRPCID) -> JSONRPCMessage {
        let refusal: JSONValue? = switch request {
        case .commandApproval, .fileChangeApproval: Self.declined
        case .elicitation: Self.refusals["mcpServer/elicitation/request"]
        case .userInput, .permissionsApproval: nil
        case .unsupported(let method): Self.refusals[method]
        }
        return refusal.map { .result(id: id, $0) } ?? .error(id: id, code: Self.unsupportedCode, message: Self.unsupportedMessage)
    }

    /// The refusals queued since the last call, oldest first. The session writes them after
    /// every `map`. At most `maxQueuedReplies` wait; past that the oldest is dropped.
    mutating func takeReplies() -> [JSONRPCMessage] {
        defer { replies = [] }
        return replies
    }

    /// Queues the refusal of a request that is not shown.
    private mutating func refuse(_ request: CodexServerRequest, id: JSONRPCID) -> [AgentEvent] {
        replies.append(automaticReply(to: request, id: id))
        if replies.count > Self.maxQueuedReplies { replies.removeFirst() }
        return []
    }

    /// The patch `itemId` changed after its approval was shown: what the user is looking at
    /// is no longer what would be approved. The approval is refused and withdrawn.
    mutating func patchChanged(_ itemId: String) -> [AgentEvent] {
        var events: [AgentEvent] = []
        for request in open {
            guard case .fileChangeApproval(let approval) = request.request, approval.itemId == itemId else { continue }
            events += refuse(request.request, id: request.id) + withdraw { $0.key == request.key }
        }
        return events
    }

    /// The open request `id`, which is then no longer open: the session answers it once, and
    /// its `serverRequest/resolved` withdraws nothing. `nil` for an id that is not open.
    /// The request is dropped here, before the answer is written: if the write then fails,
    /// the request cannot be answered again, and Codex keeps waiting until the turn or the
    /// process ends.
    mutating func takeRequest(_ id: AgentRequestID) -> (id: JSONRPCID, request: CodexServerRequest)? {
        guard let index = open.firstIndex(where: { $0.key == id.raw }) else { return nil }
        let taken = open.remove(at: index)
        return (taken.id, taken.request)
    }

    /// `serverRequest/resolved`: Codex closed a request. One still open was not answered by
    /// Octopod, so it is withdrawn.
    mutating func resolved(_ params: JSONValue) -> [AgentEvent] {
        guard let key = JSONRPCID.decode(params["requestId"]).flatMap(Self.requestKey) else { return [] }
        return withdraw { $0.key == key }
    }

    mutating func withdraw(where matches: (OpenRequest) -> Bool) -> [AgentEvent] {
        let gone = open.filter(matches)
        open.removeAll(where: matches)
        return gone.map { .approvalCancelled(AgentRequestID(raw: $0.key)) }
    }

    /// The `AgentRequestID` of a JSON-RPC id: the number, or `s:` and the string. `nil` for a
    /// string id that is not plain ASCII: its request is refused, not shown.
    static func requestKey(_ id: JSONRPCID) -> String? {
        switch id {
        case .number(let number): String(number)
        case .string(let text): isItemId(text) ? stringIdPrefix + text : nil
        }
    }

    // MARK: What is asked

    private func asked(_ request: CodexServerRequest, params: JSONValue) -> Asked? {
        switch request {
        case .commandApproval(let approval):
            // A `cwd` that is there but is not text reads as none: it must not pass as "no directory".
            Self.commandKinds.contains(approval.kind)
                ? Self.asked(approval, cwdWasRead: WireField.value(params, "cwd") == nil || approval.cwd != nil) : nil
        case .fileChangeApproval(let approval): asked(approval)
        case .elicitation(let elicitation): Self.asked(elicitation)
        case .userInput(let input): Self.asked(input, sent: params["questions"])
        case .permissionsApproval(let approval): Self.asked(approval)
        case .unsupported: nil
        }
    }

    /// A command, or a connection to a host. The working directory is shown with it.
    /// Whatever widens what it may do (more permissions, a network host, a kind other than a
    /// plain command) is shown too and makes it the user's alone to allow. It is deny-only
    /// when Codex does not offer `accept`, or names a working directory that cannot be
    /// read or shown exactly as sent. The session is offered only when Codex lists `acceptForSession`.
    private static func asked(_ approval: CodexCommandApproval, cwdWasRead: Bool) -> Asked {
        var input: [String: JSONValue] = [:]
        input["command"] = approval.command.map { .string(CodexShown.command($0)) }
        input["cwd"] = approval.cwd.map(JSONValue.string)
        var widens = approval.command == nil
        if approval.kind != plainCommandKind {
            input["kind"] = .string(approval.kind)
            widens = true
        }
        if let network = approval.network {
            input["network"] = .object(["host": .string(network.host), "protocol": .string(network.networkProtocol.rawValue)])
            widens = true
        }
        if let more = approval.additionalPermissions {
            var members: [String: JSONValue] = [:]
            members["fileSystem"] = more.fileSystem
            members["network"] = more.network.map(JSONValue.bool)
            input["additionalPermissions"] = .object(members)
            widens = true
        }
        let offered = approval.availableDecisions ?? []
        let cwd = approval.cwd.flatMap(folder)
        return Asked(
            kind: .tool(name: approval.command == nil ? networkTool : commandTool, input: .object(input)),
            readable: (approval.availableDecisions == nil || offered.contains(.accept)) && (approval.cwd == nil) == (cwd == nil) && cwdWasRead,
            toolUseId: itemId(approval.itemId), cwd: cwd, offersSessionScope: offered.contains(.acceptForSession),
            alwaysEscalate: widens, turnId: approval.turnId)
    }

    /// A patch. The request names only the item, so the changes come from the `fileChange`
    /// item, and only from one of this session's thread in the turn that runs now: an item
    /// id alone could name another thread's or an earlier turn's patch. Without it, or when
    /// it cannot be shown whole, deny-only. Never for the session: Codex does not say it
    /// offers that.
    private func asked(_ approval: CodexFileChangeApproval) -> Asked {
        let isCurrent = approval.threadId == threadId && approval.turnId == activeTurnId
        let changes = isCurrent ? patches.value(approval.itemId)?.input : nil
        var input: [String: JSONValue] = ["changes": changes ?? .array([])]
        input["grantRoot"] = approval.grantRoot.map(JSONValue.string)
        return Asked(
            kind: .tool(name: Self.patchTool, input: .object(input)), readable: changes != nil, toolUseId: Self.itemId(approval.itemId),
            alwaysEscalate: approval.grantRoot != nil, turnId: approval.turnId)
    }

    /// A request to widen the sandbox: always the user's, and never for the session. Its
    /// working directory is shown; one that cannot be shown exactly as sent makes it deny-only.
    private static func asked(_ approval: CodexPermissionsApproval) -> Asked {
        var input: [String: JSONValue] = ["permissions": approval.permissions, "cwd": .string(approval.cwd)]
        input["reason"] = approval.reason.map(JSONValue.string)
        let cwd = folder(approval.cwd)
        return Asked(
            kind: .tool(name: permissionsTool, input: .object(input)), readable: cwd != nil, toolUseId: itemId(approval.itemId), cwd: cwd,
            alwaysEscalate: true, turnId: approval.turnId)
    }

    /// An MCP server's form or page, or Codex's approval of an MCP tool call. The form is
    /// `FormSchema`'s: `nil` when it cannot be shown in full, and the broker then declines.
    /// The message is passed on as sent, so the broker can check the form carries all of it.
    private static func asked(_ elicitation: CodexElicitation) -> Asked {
        if elicitation.meta?["codex_approval_kind"] == .string(mcpApprovalKind) { return toolAsked(elicitation) }
        // The name is part of the card and of the record an answer must match (`From: …`).
        // One that cleaning changes, that is cut at `FormSchema.maxKey` or that is missing
        // could read as another server's: deny-only.
        let named = CodexShown.line(elicitation.serverName, maxLength: FormSchema.maxKey)
        let form: FormPrompt? = switch elicitation.mode {
        case "form": FormSchema.prompt(message: elicitation.message, schema: elicitation.requestedSchema, url: nil)
        case "url": elicitation.url.flatMap { FormSchema.prompt(message: elicitation.message, schema: nil, url: $0) }
        default: nil
        }
        return Asked(
            kind: .elicitation(server: named.isEmpty ? unnamedServer : named, message: elicitation.message, form: form, url: form?.url),
            readable: form != nil && !named.isEmpty && named == elicitation.serverName && !ApprovalBroker.hidesText(elicitation.message),
            turnId: elicitation.turnId)
    }

    /// An MCP tool call as `mcp__<server>__<tool>`.
    ///
    /// Whether `_meta` is Codex's own or passed through from the MCP server is not verified,
    /// so a server may be able to tag its own question as a call to a harmless tool. Two
    /// things keep that from being approved unseen: the request is always the user's to
    /// allow (never a rule's, never a bypass session's), and the card shows the request's
    /// own message next to the tool's arguments.
    ///
    /// It can be approved only when both names are shown exactly as sent, the whole message
    /// is shown (one cut at `maxElicitationBytes` is not), and the request asks for nothing
    /// but a yes or a no: one with fields to fill in or a page to open is
    /// not a tool approval.
    private static func toolAsked(_ elicitation: CodexElicitation) -> Asked {
        let message = CodexShown.block(elicitation.message, maxBytes: maxElicitationBytes)
        // Cleaned with room for all of it: the same text means nothing was cut from what is shown.
        let isWhole = message == CodexShown.block(elicitation.message, maxBytes: max(maxElicitationBytes, elicitation.message.utf8.count))
        let tool = WireField.string(elicitation.meta, "tool_name") ?? ""
        let names = [elicitation.serverName, tool]
        let exact = names.allSatisfy { CodexShown.isClean($0, maxLength: CodexShown.nameLength) && !$0.contains(where: \.isWhitespace) }
        let fields: Int = if case .object(let all)? = elicitation.requestedSchema?["properties"] { all.count } else { 0 }
        let shown = names.map { CodexShown.line($0, maxLength: CodexShown.nameLength) }
        let input: JSONValue = .object(["message": .string(message), "arguments": WireField.value(elicitation.meta, "tool_params") ?? .object([:])])
        return Asked(
            kind: .tool(name: "\(mcpPrefix)\(shown[0])__\(shown[1])", input: input),
            readable: exact && isWhole && !ApprovalBroker.hidesText(elicitation.message) && fields == 0
                && elicitation.mode == "form" && elicitation.url == nil,
            alwaysEscalate: true,
            turnId: elicitation.turnId)
    }

    /// `request_user_input`. The questions are shown only when every one Codex sent can be:
    /// each must be answered by its id, so none may be left out.
    private static func asked(_ input: CodexUserInputRequest, sent: JSONValue?) -> Asked {
        let prompt = questionPrompt(input.questions, sent: sent)
        // Text that hides something would be shown cleaned: less than Codex asked. A prompt
        // is made only from what was sent.
        let readable = if prompt != nil, let sent { !ApprovalBroker.hidesText(sent) } else { false }
        return Asked(
            kind: .question(prompt, raw: .object(["questions": sent].compactMapValues { $0 })),
            readable: readable,
            toolUseId: itemId(input.itemId), turnId: input.turnId)
    }

    private static func questionPrompt(_ questions: [CodexQuestion], sent: JSONValue?) -> QuestionPrompt? {
        guard case .array(let originals)? = sent, originals.count == questions.count, questions.count <= QuestionLimits.maxQuestions else {
            return nil
        }
        var items: [QuestionItem] = []
        for (question, original) in zip(questions, originals) {
            let options: Int = if case .array(let all)? = original["options"] { all.count } else { 0 }
            guard options == question.options.count, options <= QuestionLimits.maxOptions, let item = questionItem(question) else { return nil }
            items.append(item)
        }
        return QuestionPrompt(items: items)
    }

    /// One question, read the way an `AskUserQuestion` is (plain, bounded text), with Codex's
    /// id for it and whether its answer is a secret.
    private static func questionItem(_ question: CodexQuestion) -> QuestionItem? {
        let options = question.options.map { JSONValue.object(["label": .string($0.label), "description": .string($0.description)]) }
        let entry: JSONValue = .object(["question": .string(question.question), "header": .string(question.header), "options": .array(options)])
        guard CodexShown.isClean(question.id, maxLength: WireField.maxIdBytes),
              let parsed = QuestionPrompt.parse(toolInput: .object(["questions": .array([entry])]))?.items.first
        else { return nil }
        return QuestionItem(
            question: parsed.question, header: parsed.header, options: parsed.options, multiSelect: false, secret: question.isSecret,
            id: question.id)
    }

    /// An item id Octopod accepts, else `nil`: the approval then points at no row.
    private static func itemId(_ id: String) -> String? {
        isItemId(id) ? id : nil
    }

    /// An absolute path shown exactly as sent, else `nil`.
    private static func folder(_ path: String) -> String? {
        path.hasPrefix("/") && CodexShown.isClean(path, maxLength: CodexShown.pathLength) ? path : nil
    }
}

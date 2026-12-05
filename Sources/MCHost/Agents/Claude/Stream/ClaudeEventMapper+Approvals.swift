import Foundation
import MCProtocol

/// What the CLI asks before it goes on: `can_use_tool` (a tool, a question or a plan) and an
/// MCP server's elicitation. A request that could not be read or shown in full is marked
/// unreadable, so it can only be denied; nothing here ever answers one.
extension ClaudeEventMapper {
    static let maxPlanBytes = 64 << 10
    /// An elicitation's message is carried as sent up to this: four times what a form shows.
    static let maxElicitationBytes = 16 << 10
    static let planTool = "ExitPlanMode"
    /// The members an `ExitPlanMode` input may have: the plan, which the card shows and an
    /// approval sends back, and where the CLI saved it, which is neither shown nor sent back.
    static let planMembers: Set<String> = ["plan", "planFilePath"]
    static let planText = "plan"
    static let unnamedServer = "MCP server"

    private struct Asked {
        let kind: ApprovalRequest.Kind
        let readable: Bool
        var toolUseId: String?
        var offersSessionScope = false
        var sessionRule: String?
        var alwaysEscalate = false
    }

    /// A request the CLI waits on. An id that is already open is ignored, so what the user
    /// is looking at never changes under them; past `maxOpenApprovals` a request is not
    /// shown (the CLI keeps waiting, and nothing is allowed).
    mutating func approval(id: String, _ request: ClaudeControlRequest) -> [AgentEvent] {
        guard !openApprovals.contains(id), openApprovals.count < Self.maxOpenApprovals else { return [] }
        let asked: Asked
        switch request {
        case .canUseTool(let tool): asked = Self.asked(tool)
        case .elicitation(let elicitation): asked = Self.asked(elicitation)
        case .other: return []
        }
        openApprovals.append(id)
        return [.approval(ApprovalRequest(
            id: AgentRequestID(raw: id), kind: asked.kind, toolUseId: asked.toolUseId, cwd: lastCwd,
            offersSessionScope: asked.readable && asked.offersSessionScope && !asked.alwaysEscalate,
            alwaysEscalate: asked.alwaysEscalate,
            readable: asked.readable,
            sessionRule: asked.readable && asked.offersSessionScope && !asked.alwaysEscalate ? asked.sessionRule : nil))]
    }

    /// The CLI withdrew a request (an interrupt does this). Only an open one is withdrawn.
    mutating func withdraw(_ id: String) -> [AgentEvent] {
        guard let index = openApprovals.firstIndex(of: id) else { return [] }
        openApprovals.remove(at: index)
        return [.approvalCancelled(AgentRequestID(raw: id))]
    }

    /// The session answered `id`: it is no longer open, so nothing withdraws it later.
    mutating func resolved(_ id: AgentRequestID) {
        openApprovals.removeAll { $0 == id.raw }
    }

    // MARK: Tools, questions and plans

    private static func asked(_ tool: ClaudeToolRequest) -> Asked {
        switch tool.toolName {
        case QuestionLimits.toolName:
            let prompt = QuestionPrompt.parse(toolInput: tool.input)
            // Text that hides something would be shown cleaned: less than the CLI asked.
            return Asked(
                kind: .question(prompt, raw: tool.input), readable: prompt != nil && !ApprovalBroker.hidesText(tool.input),
                toolUseId: tool.toolUseId)
        case planTool:
            let raw = tool.input["plan"]?.stringValue ?? ""
            let text = TextSanitizer.multiline(raw, maxBytes: maxPlanBytes)
            // A member the card does not show (`allowedPrompts`, anything new) makes the plan
            // deny-only. `planFilePath` is the CLI's own note of where it saved the plan: it
            // is tolerated, and never sent back.
            // A plan that hides text (an escape sequence takes what it carries with it when
            // the plan is cleaned) would be shown as less than it says: deny-only too.
            let shown = hasOnly(planMembers, tool.input) && !text.isEmpty && raw.utf8.count <= maxPlanBytes
                && !ApprovalBroker.hidesText(raw)
            return Asked(kind: .plan(text: text, raw: tool.input), readable: shown, toolUseId: tool.toolUseId)
        default:
            // A name that had to be cleaned could read as another tool's: deny only. So is an
            // input with a member the card does not show: an allow sends the input back whole.
            let name = ClaudeToolSummary.displayName(tool.toolName)
            // The session is offered only when what it adds can be said exactly.
            let rule = ClaudeOutbound.sessionRule(tool.suggestions)
            return Asked(
                kind: .tool(name: name, input: tool.input),
                readable: name == tool.toolName && Headline.showsWholeInput(toolName: name, input: tool.input),
                toolUseId: tool.toolUseId, offersSessionScope: rule != nil, sessionRule: rule,
                alwaysEscalate: Headline.disablesSandbox(toolName: name, input: tool.input))
        }
    }

    /// True when `input` is an object with no member outside `members`.
    private static func hasOnly(_ members: Set<String>, _ input: JSONValue) -> Bool {
        guard case .object(let fields) = input else { return false }
        return fields.keys.allSatisfy(members.contains)
    }

    // MARK: Elicitations

    /// An MCP server's form or page. `FormSchema` alone decides what is a form: the same
    /// reading the approval broker checks an answer against. The request is readable only
    /// when the form says everything the server said:
    /// - the message is carried as sent (so the broker can compare it with the form's), and
    ///   only when it fits `maxElicitationBytes`; a longer one is cut, and deny-only;
    /// - the form passes `FormSchema.isShownInFull` and `FormSchema.carries`;
    /// - the server's name needed no cleaning and fits `FormSchema.maxKey`: a name that is
    ///   shown cleaned or cut could read as another server's.
    /// A page's address is carried only when the form took it (`http` or `https`, a host, no
    /// user part, nothing hidden).
    private static func asked(_ elicitation: ClaudeElicitation) -> Asked {
        let named = TextSanitizer.plain(String(elicitation.serverName.prefix(4 * FormSchema.maxKey)), maxLength: FormSchema.maxKey)
        let server = named.isEmpty ? unnamedServer : named
        let raw = elicitation.message
        guard raw.utf8.count <= maxElicitationBytes else {
            let cut = TextSanitizer.multiline(raw, maxBytes: maxElicitationBytes)
            return Asked(kind: .elicitation(server: server, message: cut, form: nil, url: nil), readable: false)
        }
        // No mode is a form (MCP's default). A mode Octopod does not know is neither.
        let form: FormPrompt? = switch elicitation.mode {
        case nil, "form": FormSchema.prompt(message: raw, schema: elicitation.schema, url: nil)
        case "url": elicitation.url.flatMap { FormSchema.prompt(message: raw, schema: nil, url: $0) }
        default: nil
        }
        let whole = form.map { FormSchema.isShownInFull($0) && FormSchema.carries($0, message: raw, url: $0.url) } ?? false
        return Asked(
            kind: .elicitation(server: server, message: raw, form: form, url: form?.url),
            readable: whole && named == elicitation.serverName && !ApprovalBroker.hidesText(raw))
    }
}

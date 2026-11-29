import Foundation
import MCProtocol

/// What the CLI asks before it goes on: `can_use_tool` (a tool, a question or a plan) and an
/// MCP server's elicitation. A request that could not be read or shown in full is marked
/// unreadable, so it can only be denied; nothing here ever answers one.
extension ClaudeEventMapper {
    static let maxPlanBytes = 64 << 10
    static let maxElicitationBytes = 4 << 10
    static let maxURLLength = 2_048
    static let maxFormFields = 32
    static let maxFormChoices = 64
    static let maxFieldKeyLength = 64
    static let maxFieldLabelLength = 120
    static let planTool = "ExitPlanMode"
    /// What a plan card shows of an `ExitPlanMode` input: the plan, and where it was saved.
    static let planMembers: Set<String> = ["plan", "planFilePath"]
    static let unnamedServer = "MCP server"
    private static let webSchemes: Set<String> = ["https", "http"]

    private struct Asked {
        let kind: ApprovalRequest.Kind
        let readable: Bool
        var toolUseId: String?
        var offersSessionScope = false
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
            offersSessionScope: asked.readable && asked.offersSessionScope, alwaysEscalate: false,
            readable: asked.readable))]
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
            return Asked(kind: .question(prompt, raw: tool.input), readable: prompt != nil, toolUseId: tool.toolUseId)
        case planTool:
            let raw = tool.input["plan"]?.stringValue ?? ""
            let text = TextSanitizer.multiline(raw, maxBytes: maxPlanBytes)
            // Approving sends the whole input back, so a member the card does not show
            // (`allowedPrompts`, anything new) makes the plan deny-only.
            let shown = hasOnly(planMembers, tool.input) && !text.isEmpty && raw.utf8.count <= maxPlanBytes
            return Asked(kind: .plan(text: text, raw: tool.input), readable: shown, toolUseId: tool.toolUseId)
        default:
            // A name that had to be cleaned could read as another tool's: deny only.
            let name = ClaudeToolSummary.displayName(tool.toolName)
            return Asked(
                kind: .tool(name: name, input: tool.input), readable: name == tool.toolName, toolUseId: tool.toolUseId,
                offersSessionScope: tool.suggestions.contains(where: ClaudeOutbound.isEchoable))
        }
    }

    /// True when `input` is an object with no member outside `members`.
    private static func hasOnly(_ members: Set<String>, _ input: JSONValue) -> Bool {
        guard case .object(let fields) = input else { return false }
        return fields.keys.allSatisfy(members.contains)
    }

    // MARK: Elicitations

    private static func asked(_ elicitation: ClaudeElicitation) -> Asked {
        let named = TextSanitizer.plain(elicitation.serverName, maxLength: maxNameLength)
        let server = named.isEmpty ? unnamedServer : named
        let message = TextSanitizer.multiline(elicitation.message, maxBytes: maxElicitationBytes)
        if elicitation.mode == "url" {
            let url = elicitation.url.flatMap(webURL)
            return Asked(kind: .elicitation(server: server, message: message, form: nil, url: url), readable: url != nil)
        }
        let form = form(elicitation, message: message)
        return Asked(kind: .elicitation(server: server, message: message, form: form, url: nil), readable: form != nil)
    }

    /// An `http` or `https` address with a host, no user or password part (which can make
    /// one host read as another) and nothing hidden in it, else `nil`.
    private static func webURL(_ raw: String) -> String? {
        guard isClean(raw, maxLength: maxURLLength), !raw.contains(" "), let parts = URLComponents(string: raw),
              let scheme = parts.scheme?.lowercased(), webSchemes.contains(scheme), parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil
        else { return nil }
        return raw
    }

    /// A flat schema as fields, in the server's order and then by name. `nil` when it cannot
    /// be shown in full: no properties, too many, or a name that would have to be cleaned
    /// (the name is sent back as the answer's key).
    private static func form(_ elicitation: ClaudeElicitation, message: String) -> FormPrompt? {
        guard case .object(let properties)? = elicitation.schema?["properties"], properties.count <= maxFormFields,
              properties.keys.allSatisfy({ isClean($0, maxLength: maxFieldKeyLength) })
        else { return nil }
        let required = Set(ClaudeWireRead.list(elicitation.schema?["required"]) { $0.stringValue })
        var seen: Set<String> = []
        let fields = (elicitation.propertyOrder + properties.keys.sorted()).compactMap { key -> FormField? in
            guard let property = properties[key], seen.insert(key).inserted else { return nil }
            let title = TextSanitizer.plain(
                String((property["title"]?.stringValue ?? "").prefix(4 * maxFieldLabelLength)), maxLength: maxFieldLabelLength)
            return FormField(key: key, label: title.isEmpty ? key : title, kind: fieldKind(property), required: required.contains(key))
        }
        return FormPrompt(message: message, fields: fields, url: nil)
    }

    private static func fieldKind(_ property: JSONValue) -> FormField.Kind {
        switch property["type"]?.stringValue {
        case "string":
            guard let options = property["enum"] else { return .text }
            guard case .array(let all) = options, (1...maxFormChoices).contains(all.count) else { return .unknown }
            let labels = all.compactMap(\.stringValue).filter { isClean($0, maxLength: maxFieldLabelLength) }
            return labels.count == all.count ? .choice(labels) : .unknown
        case "number", "integer": return .number
        case "boolean": return .boolean
        default: return .unknown
        }
    }
}

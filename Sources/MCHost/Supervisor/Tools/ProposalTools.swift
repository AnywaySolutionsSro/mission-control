import Foundation
import MCProtocol

/// The mutating tools. None of them acts: each validates what the model asked for and
/// returns a `ThreadAction`, which the user sees as a confirmation card. Starting a session,
/// setting a logo and sending text to a session happen only on the user's click, through
/// the request that click sends (`startSession`, `setProjectLogo`, `sendText`).
enum ProposalTools {
    static let proposeLogo = "propose_project_logo"
    static let proposeReply = "propose_session_reply"
    static let maxReplyBytes = 4 << 10
    static let replyCommand = "refused: a reply cannot start with a command"
    static let replyMark = "refused: a reply cannot start with a combining mark"

    static let group = SupervisorToolGroup(
        name: "proposals", tools: tools(delegation: DelegationTools.isOffered),
        guidance: "When the user asks you to start a session (for example \"start a session with the second idea\"), call "
            + "\(SessionProposal.tool) once, with the idea's id from the open ideas list and/or a prompt, and say in one "
            + "line what the session would do; the user picks how much it may do and starts it, so never claim a session "
            + "has started. For a logo, look with \(ProjectReadTools.findLogos) and call \(proposeLogo) with the best few; "
            + "to tell a session something, call \(proposeReply).")

    /// The group's tools: v1's `propose_session` gives way to the delegation tool of that
    /// name (which still takes an idea's id) once the chat offers the delegation tools.
    static func tools(delegation: Bool) -> [SupervisorTool] {
        delegation ? all.filter { $0.name != SessionProposal.tool } : all
    }

    static let all: [SupervisorTool] = [
        tool(
            SessionProposal.tool, SessionProposal.description,
            ["ideaId": SupervisorTool.string("The id of an open idea"),
             "prompt": .object(["type": .string("string"), "maxLength": .number(Double(SessionProposal.maxPromptBytes))])]
        ) { input, context in
            Result { () throws(SessionProposal.Refused) in
                try SessionProposal.validate(input, projectPath: context.projectPath, ideas: context.ideas)
            }.mapError { ToolRefusal($0.reason) }
        },
        tool(
            proposeLogo,
            "Propose 1 to \(ProjectLogoLimits.maxProposed) images of this project as its logo, when the user asks for one: "
                + "paths from the project root, best first, found with \(ProjectReadTools.findLogos). The user picks one "
                + "from a grid.",
            ["paths": .object([
                "type": .string("array"), "items": SupervisorTool.string, "minItems": .number(1),
                "maxItems": .number(Double(ProjectLogoLimits.maxProposed)),
            ])],
            required: ["paths"],
            proposeLogo(_:_:)
        ),
        tool(
            proposeReply,
            "Propose a message to one of this project's sessions, when the user asks you to tell it something. The user "
                + "confirms the text.",
            ["sessionId": SupervisorTool.sessionIdField,
             "text": .object(["type": .string("string"), "maxLength": .number(Double(maxReplyBytes))])],
            required: ["sessionId", "text"],
            proposeReply(_:_:)
        ),
    ]

    private static func tool(
        _ name: String, _ description: String, _ properties: [String: JSONValue], required: [String] = [],
        _ run: @escaping @Sendable (JSONValue, ToolContext) async -> Result<ThreadAction, ToolRefusal>
    ) -> SupervisorTool {
        SupervisorTool(
            name: name, description: description, inputSchema: SupervisorTool.schema(properties, required: required),
            kinds: [.chat], needsProject: true, handler: .propose(run))
    }

    /// The named images that pass as logos, with their thumbnails, as a choice for the user.
    @Sendable static func proposeLogo(_ input: JSONValue, _ context: ToolContext) async -> Result<ThreadAction, ToolRefusal> {
        guard let files = context.files, case .array(let values)? = input["paths"] else {
            return .failure(ToolRefusal("refused: give the paths of the images to propose"))
        }
        let finder = LogoFinder(files: files)
        var candidates: [ProjectLogoCandidate] = []
        var seen: Set<String> = []
        var remaining = ProjectLogoLimits.maxProposedBytes
        for path in values.compactMap(\.stringValue).prefix(ProjectLogoLimits.maxProposed) {
            guard case .success(let thumbnail) = finder.thumbnail(of: path), seen.insert(thumbnail.hash).inserted,
                  thumbnail.png.count <= remaining
            else { continue }
            remaining -= thumbnail.png.count
            candidates.append(ProjectLogoCandidate(relativePath: path, thumbnail: thumbnail.png))
        }
        guard !candidates.isEmpty else {
            return .failure(ToolRefusal("refused: none of those paths is a usable image inside the project"))
        }
        return .success(.chooseProjectLogo(projectPath: context.projectPath, candidates: candidates))
    }

    /// A message for one of the project's sessions: plain text within the composer's rules.
    @Sendable static func proposeReply(_ input: JSONValue, _ context: ToolContext) async -> Result<ThreadAction, ToolRefusal> {
        guard let session = AppReadTools.session(input, context), session.projectPath == context.projectPath else {
            return .failure(ToolRefusal("refused: no session of this project has that id"))
        }
        let text = SupervisorText.clean(input["text"]?.stringValue ?? "", maxBytes: maxReplyBytes)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = text.unicodeScalars.first else { return .failure(ToolRefusal("refused: give the text to send")) }
        // As a session's brief (`SessionBriefCheck`): no command, even with a mark joined to
        // it, and no leading mark. A reply is the user's message, never a slash command.
        guard first != "/" else { return .failure(ToolRefusal(replyCommand)) }
        guard first.properties.generalCategory != .nonspacingMark else { return .failure(ToolRefusal(replyMark)) }
        return .success(.replyToSession(sessionId: session.id, text: text))
    }
}

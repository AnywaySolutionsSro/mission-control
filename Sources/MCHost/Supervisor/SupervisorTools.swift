import Foundation
import MCProtocol

/// The supervisor's tool layer: one registry of MCP-style tools (`SupervisorTool`) over the
/// app's features.
///
/// - Read tools run on the host in Swift and return text: the project's files (confined to
///   its root, no shell, no writes, no network), its git state and logo candidates, and the
///   app's projects, sessions, decisions, usage and artifacts, and the Studio's disk.
/// - Mutating tools never act. Each returns a proposal (`ThreadAction`) that reaches the
///   user as a confirmation card; only the user's click does anything, through the same
///   request any other click sends.
/// - An ideas run answers through `submit_ideas`, whose input is the structured answer.
/// - Each family of tools is one `SupervisorToolGroup`; a run is offered the tools of its
///   kind and spends a `RunAllowance` (`SupervisorToolGroup.swift`).
///
/// The registry lists itself the way an MCP server does (`mcpToolList`), so it can later be
/// served to sessions. That server is not built, and `isExposedToSessions` is off.
enum SupervisorTools {
    static let readFile = "read_file"
    static let listDirectory = "list_dir"
    static let search = "search"
    static let submitIdeas = "submit_ideas"
    /// Tool calls run from one model response; the rest are answered "refused" unrun, so
    /// one reply cannot queue unbounded file work on the host.
    static let maxCallsPerResponse = 8
    static let tooManyCalls = "refused: at most \(maxCallsPerResponse) tool calls per reply; ask again for the rest"

    /// Every group's tools (`groups`, in `SupervisorToolGroup.swift`).
    static let registry = SupervisorToolRegistry(tools: groups.flatMap(\.tools))

    static let ideaSchema: JSONValue = try! JSONDecoder().decode(JSONValue.self, from: Data(IdeaSchema.json.utf8))

    static let submitIdeasDefinition: JSONValue = .object([
        "name": .string(submitIdeas),
        "description": .string("Submit your ideas. Call this exactly once, as your final answer."),
        "input_schema": ideaSchema,
    ])
}

struct SupervisorToolRegistry: Sendable {
    /// Whether sessions may reach these tools through an MCP server. Nothing serves them
    /// yet; turning this on is a decision for the user, with that server.
    static let isExposedToSessions = false

    let tools: [SupervisorTool]

    func tool(named name: String) -> SupervisorTool? {
        tools.first { $0.name == name }
    }

    func offered(in context: ToolContext) -> [SupervisorTool] {
        tools.filter { $0.isOffered(in: context) }
    }

    /// The `tools` of a Messages API request for this run.
    func definitions(in context: ToolContext) -> [JSONValue] {
        offered(in: context).map(\.apiDefinition) + (context.kind == .ideas ? [SupervisorTools.submitIdeasDefinition] : [])
    }

    /// Every tool as the result of an MCP `tools/list` request.
    var mcpToolList: JSONValue {
        .object(["tools": .array(tools.map(\.mcpDefinition))])
    }
}

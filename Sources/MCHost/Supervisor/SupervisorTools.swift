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
///
/// The registry lists itself the way an MCP server does (`mcpToolList`), so it can later be
/// served to sessions. That server is not built, and `isExposedToSessions` is off.
enum SupervisorTools {
    static let readFile = "read_file"
    static let listDirectory = "list_dir"
    static let search = "search"
    static let submitIdeas = "submit_ideas"
    /// Bytes of tool output one run may receive in total.
    static let maxRunBytes = 256 << 10
    /// Tool calls run from one model response; the rest are answered "refused" unrun, so
    /// one reply cannot queue unbounded file work on the host.
    static let maxCallsPerResponse = 8
    static let tooManyCalls = "refused: at most \(maxCallsPerResponse) tool calls per reply; ask again for the rest"

    static let registry = SupervisorToolRegistry(tools: ProjectReadTools.all + AppReadTools.all + ProposalTools.all + HousekeepingTools.all)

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

    /// Runs one call. A read tool's text is untrusted (repository and session content);
    /// `remaining` is the run's tool-output allowance, reduced by what is returned. A
    /// mutating tool only ever yields a proposal.
    func call(_ name: String, input: JSONValue, context: ToolContext, remaining: inout Int) async -> ToolOutcome {
        guard let tool = tool(named: name), tool.isOffered(in: context) else {
            return .refused("unknown tool or missing arguments")
        }
        switch tool.handler {
        case .propose(let propose):
            switch await propose(input, context) {
            case .success(let action): return .proposal(action)
            case .failure(let refusal): return .refused(refusal.reason)
            }
        case .read(let read):
            guard remaining > 0 else { return .refused("refused: this run has read all it may") }
            switch await read(input, context) {
            case .success(let text):
                let bounded = SupervisorText.bounded(text, maxBytes: remaining)
                remaining -= max(bounded.utf8.count, 1)
                return .text(bounded)
            case .failure(let refusal):
                return .refused(refusal.reason)
            }
        }
    }
}

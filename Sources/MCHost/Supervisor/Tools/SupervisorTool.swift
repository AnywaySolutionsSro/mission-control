import Foundation
import MCProtocol

/// What the engine lets the supervisor's tools read beyond the store and the project's
/// files. Reads only, by construction: there is no closure here that changes anything, so
/// no tool, whatever the model asks, can act on the app.
public struct SupervisorAppAccess: Sendable {
    /// The subscription's limits as last reported, if any.
    public var usage: @Sendable () async -> SubscriptionUsage?
    /// A listed project's git state.
    public var git: @Sendable (_ projectPath: String) async -> GitInfo?
    /// A session's artifacts; nil for a session the host does not run.
    public var artifacts: @Sendable (_ sessionId: String) async -> [ArtifactInfo]?
    /// Recent excerpts of a session's conversation, raw (the tool cleans and fences them).
    public var sessionTimeline: @Sendable (_ sessionId: String) async -> [String]
    /// A fresh scan for AI leftovers; nil when the host does not keep house.
    public var leftovers: @Sendable () async -> HousekeepingReport?
    /// Names and sizes under a folder; nil for one housekeeping may not look at.
    public var diskUsage: @Sendable (_ path: String, _ depth: Int) async -> String?

    public init(
        usage: @escaping @Sendable () async -> SubscriptionUsage? = { nil },
        git: @escaping @Sendable (_ projectPath: String) async -> GitInfo? = { _ in nil },
        artifacts: @escaping @Sendable (_ sessionId: String) async -> [ArtifactInfo]? = { _ in nil },
        sessionTimeline: @escaping @Sendable (_ sessionId: String) async -> [String] = { _ in [] },
        leftovers: @escaping @Sendable () async -> HousekeepingReport? = { nil },
        diskUsage: @escaping @Sendable (_ path: String, _ depth: Int) async -> String? = { _, _ in nil }
    ) {
        self.leftovers = leftovers
        self.diskUsage = diskUsage
        self.usage = usage
        self.git = git
        self.artifacts = artifacts
        self.sessionTimeline = sessionTimeline
    }
}

/// Everything one run's tool calls may see: the project the run is about (if any), and the
/// app as the host knew it when the run started.
struct ToolContext: Sendable {
    var kind: SupervisorRunKind = .chat
    /// The project the file tools are confined to; nil when the run has none.
    var files: ProjectFiles?
    var projectPath = ""
    /// The project's open ideas (`propose_session`).
    var ideas: [SupervisorIdea] = []
    /// Whether this run's reply can carry a proposal the user may act on (a project thread).
    var allowsProposals = false
    /// Whether the reply can carry a proposal the panel shows (a clean-up).
    var allowsPanelProposals = false
    var projects: [ProjectInfo] = []
    var sessions: [SessionInfo] = []
    var decisions: [DecisionRecord] = []
    var app = SupervisorAppAccess()
}

/// Why a tool call produced nothing; told to the model as an error result.
struct ToolRefusal: Error, Equatable {
    let reason: String

    init(_ reason: String) {
        self.reason = reason
    }
}

/// One tool of the supervisor, defined the way the Model Context Protocol defines tools: a
/// name, a description, a JSON Schema for its input, and a handler.
///
/// The handler's type is the safety property. A `read` tool returns text. A `propose` tool
/// returns a `ThreadAction`: a proposal that travels to the user as a confirmation card and
/// does nothing until they click it. No handler is given anything that can change the app.
struct SupervisorTool: Sendable {
    enum Handler: Sendable {
        case read(@Sendable (JSONValue, ToolContext) async -> Result<String, ToolRefusal>)
        case propose(@Sendable (JSONValue, ToolContext) async -> Result<ThreadAction, ToolRefusal>)
    }

    let name: String
    let description: String
    /// A JSON Schema object.
    let inputSchema: JSONValue
    /// The run kinds it is offered to.
    let kinds: Set<SupervisorRunKind>
    /// Offered only when the run has a project to read.
    let needsProject: Bool
    /// A proposing tool whose card the supervisor panel shows too, not only a project thread.
    var worksInPanel = false
    let handler: Handler

    var isReadOnly: Bool {
        if case .read = handler { return true }
        return false
    }

    func isOffered(in context: ToolContext) -> Bool {
        kinds.contains(context.kind) && (!needsProject || context.files != nil)
            && (isReadOnly || context.allowsProposals || (worksInPanel && context.allowsPanelProposals))
    }

    /// The tool as the Messages API takes it.
    var apiDefinition: JSONValue {
        .object(["name": .string(name), "description": .string(description), "input_schema": inputSchema])
    }

    /// The tool as an MCP server lists it (`tools/list`).
    var mcpDefinition: JSONValue {
        .object([
            "name": .string(name),
            "description": .string(description),
            "inputSchema": inputSchema,
            "annotations": .object(["readOnlyHint": .bool(isReadOnly), "destructiveHint": .bool(false)]),
        ])
    }

    // MARK: - Schemas

    static let string: JSONValue = .object(["type": .string("string")])

    static func string(_ description: String) -> JSONValue {
        .object(["type": .string("string"), "description": .string(description)])
    }

    static func integer(_ description: String) -> JSONValue {
        .object(["type": .string("integer"), "description": .string(description)])
    }

    static func schema(_ properties: [String: JSONValue] = [:], required: [String] = []) -> JSONValue {
        .object([
            "type": .string("object"),
            "properties": .object(properties),
            "required": .array(required.map(JSONValue.string)),
            "additionalProperties": .bool(false),
        ])
    }
}

/// What one tool call came to.
enum ToolOutcome: Equatable, Sendable {
    /// Untrusted text for the model (fenced by the caller).
    case text(String)
    case refused(String)
    /// A valid proposal: kept for the reply, shown to the user as a card.
    case proposal(ThreadAction)
}

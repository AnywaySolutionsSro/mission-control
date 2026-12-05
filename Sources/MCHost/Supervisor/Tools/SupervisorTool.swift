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
    /// What a session changed against a base, as the review lists it; nil for a session the host does not run.
    public var changes: @Sendable (_ sessionId: String, _ base: ReviewBase) async -> ChangeList?
    /// One changed file's diff, as the review serves it; nil for a session the host does not run.
    public var fileDiff: @Sendable (_ sessionId: String, _ path: String, _ base: ReviewBase) async -> FileDiff?
    /// The text of a listed text artifact of at most `maxBytes` bytes; nil for anything else.
    public var artifactText: @Sendable (_ sessionId: String, _ relativePath: String, _ maxBytes: Int) async -> String?
    /// A listed project's git state without GitHub (no `gh` runs), for `propose_git_action`.
    public var gitState: @Sendable (_ projectPath: String) async -> GitInfo? = { _ in nil }
    /// The worktree a session works in; nil for a session without one of its own.
    public var sessionDirectory: @Sendable (_ sessionId: String) async -> String? = { _ in nil }
    /// Whether the Studio is at a quiet moment (spec §16.1): no session working, a low load and
    /// a calm machine. Without an engine it is never quiet.
    public var quiet: @Sendable () async -> Bool = { false }
    /// The size and free space of the home folder's volume; nil when they cannot be read.
    public var volume: @Sendable () async -> (total: Int64, free: Int64)? = { nil }
    /// Housekeeping's last scan, as it is (never a new one); nil before the first.
    public var housekeepingReport: @Sendable () async -> HousekeepingReport? = { nil }
    /// Whether other heavy work runs now (a housekeeping scan or clean-up): the initiative
    /// checks wait for it.
    public var heavyWork: @Sendable () async -> Bool = { false }
    /// The agents' CLIs as the inventory last saw them (version, usable, signed in); none
    /// before the first check.
    public var agents: @Sendable () async -> [AgentStatus] = { [] }
    /// A session's live state as the engine holds it; nil for a session the host does not know.
    public var sessionState: @Sendable (_ sessionId: String) async -> SupervisorSessionState? = { _ in nil }
    /// A session's latest tool calls and notices, oldest first, at most `limit`, raw (the
    /// tool cleans them); none for a session the host does not know or has not been fed.
    public var sessionActivity: @Sendable (_ sessionId: String, _ limit: Int) async -> [TimelineItem] = { _, _ in [] }
    /// The catalog of the agent's most recently active session the host holds (its commands,
    /// models and efforts); nil when it holds none.
    public var catalog: @Sendable (_ agent: AgentKind) async -> SessionCatalog? = { _ in nil }
    /// When a client last asked for one of the session's file diffs (the review opened); nil
    /// when the host has no record of it.
    public var reviewOpenedAt: @Sendable (_ sessionId: String) async -> Date? = { _ in nil }
    /// One fresh sample of the Studio's health, with the load of these sessions only; nil when
    /// the host cannot take one.
    public var health: @Sendable (_ sessionIds: [String]) async -> StudioHealth? = { _ in nil }
    /// What the processes of these sessions listen on, from one fresh scan; nil when the host
    /// cannot scan.
    public var ports: @Sendable (_ sessionIds: [String]) async -> SupervisorPortScan? = { _ in nil }
    /// A session's tool calls from the timeline the engine holds, and when its review was last
    /// opened, for `session_checks` and `ship_readiness`; nil for a session the host does not know.
    public var sessionWork: @Sendable (_ sessionId: String) async -> SupervisorSessionWork? = { _ in nil }
    /// A session's checkout's git state without GitHub (no `gh` runs), for `ship_readiness`;
    /// nil for a session the host does not know.
    public var sessionGit: @Sendable (_ sessionId: String) async -> GitInfo? = { _ in nil }
    /// The engine's clock and when each working session's turn began and last showed
    /// something new, for `attention`. Without an engine: now, and no spans.
    public var attentionFacts: @Sendable () async -> SupervisorAttentionFacts = { SupervisorAttentionFacts(now: Date(), working: [:]) }

    public init(
        usage: @escaping @Sendable () async -> SubscriptionUsage? = { nil },
        git: @escaping @Sendable (_ projectPath: String) async -> GitInfo? = { _ in nil },
        artifacts: @escaping @Sendable (_ sessionId: String) async -> [ArtifactInfo]? = { _ in nil },
        sessionTimeline: @escaping @Sendable (_ sessionId: String) async -> [String] = { _ in [] },
        leftovers: @escaping @Sendable () async -> HousekeepingReport? = { nil },
        diskUsage: @escaping @Sendable (_ path: String, _ depth: Int) async -> String? = { _, _ in nil },
        changes: @escaping @Sendable (_ sessionId: String, _ base: ReviewBase) async -> ChangeList? = { _, _ in nil },
        fileDiff: @escaping @Sendable (_ sessionId: String, _ path: String, _ base: ReviewBase) async -> FileDiff? = { _, _, _ in nil },
        artifactText: @escaping @Sendable (_ sessionId: String, _ relativePath: String, _ maxBytes: Int) async -> String? = { _, _, _ in nil }
    ) {
        self.changes = changes
        self.fileDiff = fileDiff
        self.artifactText = artifactText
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
    /// Whether the run is one project's own (its thread, its summary, its ideas), not the
    /// supervisor panel's. Such a run reads the sessions of its project only.
    var isProjectThread = false
    /// Whether the reply can carry a proposal the panel shows (a clean-up).
    var allowsPanelProposals = false
    var projects: [ProjectInfo] = []
    var sessions: [SessionInfo] = []
    var decisions: [DecisionRecord] = []
    var app = SupervisorAppAccess()
    /// Read-only git for the run's git tools (never a raw process runner); nil when none is given.
    var git: (any SupervisorGitReading)?
    /// A listed project by its name, for the tools that look at another project.
    var project: @Sendable (_ name: String) -> ProjectLookup = { _ in .unknown }
    /// The supervisor's own records (ideas, summary, budget).
    var reads = SupervisorSelfReads()
    /// The user's home folder, shown as "~" in the paths a tool returns.
    var home = ""
    /// A wake's run (`SupervisorService+Events`): the read tools of `SupervisorTool.wakeTools`
    /// and only the next-step proposal.
    var isWake = false
}

extension ToolContext {
    /// The sessions a tool may list or read by id. A project's own run (`isProjectThread`)
    /// reads the sessions of its project only; the supervisor panel reads every session.
    var readableSessions: [SessionInfo] {
        isProjectThread ? sessions.filter { $0.projectPath == projectPath } : sessions
    }
}

/// A project named by the model, matched exactly (case-insensitive) against the projects the
/// host lists. Nothing else can be opened: a path or an unlisted name is unknown.
enum ProjectLookup: Sendable {
    case found(ProjectInfo, ProjectFiles)
    case unknown
    /// More than one listed project has that name.
    case ambiguous

    static let unknownReason = "refused: no listed project has that name"
    static let ambiguousReason = "refused: more than one project has that name"

    /// The listed project called `name`, with its files.
    static func match(_ name: String, in projects: [ProjectInfo]) -> ProjectLookup {
        let matches = projects.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        guard matches.count == 1, let project = matches.first else { return matches.isEmpty ? .unknown : .ambiguous }
        guard let files = ProjectFiles(root: URL(fileURLWithPath: project.path)) else { return .unknown }
        return .found(project, files)
    }
}

/// The supervisor's own records, read through the service's ledger, and its suggestions
/// feed. Reads only.
struct SupervisorSelfReads: Sendable {
    /// A project's ideas, each with its dismissal reason when it was dismissed.
    var ideas: @Sendable (_ projectPath: String) async -> [(idea: SupervisorIdea, dismissReason: String?)]
    /// The project's latest summary.
    var summary: @Sendable (_ projectPath: String) async -> ProjectSummary?
    /// The supervisor's spending this period.
    var budget: @Sendable () async -> SupervisorBudget?
    /// The suggestions feed of a project, or (nil) everything, with the count left out.
    var suggestions: @Sendable (_ projectPath: String?) async -> (items: [Suggestion], more: Int)
    /// The board: a project's goals with their plans, or (nil) every goal's. None until a board exists.
    var board: @Sendable (_ projectPath: String?) async -> [GoalWithSteps] = { _ in [] }
    /// An agent's last known catalog (its commands, models and modes); nil when none is known.
    var catalog: @Sendable (_ agent: AgentKind) async -> SessionCatalog? = { _ in nil }
    /// The saved notes of a project, or (nil) the global ones, oldest first.
    var notes: @Sendable (_ projectPath: String?) async -> [SupervisorNote] = { _ in [] }

    init(
        ideas: @escaping @Sendable (_ projectPath: String) async -> [(idea: SupervisorIdea, dismissReason: String?)] = { _ in [] },
        summary: @escaping @Sendable (_ projectPath: String) async -> ProjectSummary? = { _ in nil },
        budget: @escaping @Sendable () async -> SupervisorBudget? = { nil },
        suggestions: @escaping @Sendable (_ projectPath: String?) async -> (items: [Suggestion], more: Int) = { _ in ([], 0) }
    ) {
        self.ideas = ideas
        self.summary = summary
        self.budget = budget
        self.suggestions = suggestions
    }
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

    /// What one call takes from the run's allowance besides its output bytes.
    enum Cost: Sendable {
        case none
        /// It starts a git process.
        case subprocess
        /// It reaches GitHub through the app's own `gh` call.
        case external
        /// It scans the Studio's disk (`HousekeepingTools`).
        case scan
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
    /// Spent from the run's allowance before the handler runs.
    var cost: Cost = .none
    let handler: Handler

    var isReadOnly: Bool {
        if case .read = handler { return true }
        return false
    }

    func isOffered(in context: ToolContext) -> Bool {
        // A briefing reads only these, whatever its context says, and never proposes.
        if context.kind == .briefing { return isReadOnly && !needsProject && Self.briefingTools.contains(name) }
        guard kinds.contains(context.kind), !needsProject || context.files != nil else { return false }
        // A wake reads only what the next step of its own goal needs (`wakeTools`), never across projects.
        if context.isWake { return (isReadOnly && Self.wakeTools.contains(name)) || Self.wakeProposal(name) }
        return isReadOnly || context.allowsProposals || (worksInPanel && context.allowsPanelProposals)
    }

    /// The one proposing tool a wake is offered: the delegation tools' `propose_session` (the
    /// next step, as a brief), and only while the chat offers them (`DelegationTools.isOffered`,
    /// which also takes v1's tool of that name away). Until then a wake proposes nothing.
    static func wakeProposal(_ name: String, delegation: Bool = DelegationTools.isOffered) -> Bool {
        delegation && name == DelegationTools.proposeSession
    }

    /// The read tools a wake is offered (Z3 I1): its own project's files and git, its own
    /// project's sessions, decisions and ideas, the board (its project's only, as in any
    /// project thread), what needs the user and its own spending. Nothing that names another
    /// project (`search_projects`, `read_project_file`, `read_summary`, `list_projects`), nothing
    /// about other projects' sessions (`git_worktrees`, `get_usage`) and nothing that reaches
    /// out of the Mac (`pull_request`, `ship_readiness`, `git_status`: each may ask GitHub) or
    /// scans the Studio. A wake runs unattended and its one proposal may
    /// start under a grant, so it never carries another project's text into one.
    static let wakeTools: Set<String> = [
        SupervisorTools.readFile, SupervisorTools.listDirectory, SupervisorTools.search,
        ProjectNavTools.projectTree, ProjectNavTools.findFiles,
        GitReadTools.log, GitReadTools.show, GitReadTools.diff, GitReadTools.branches,
        AppReadTools.listSessions, AppReadTools.sessionTimeline, AppReadTools.listArtifacts, AppReadTools.listDecisions,
        SessionReadTools.sessionState, SessionReadTools.sessionActivity, SessionReadTools.agentStatus,
        FollowTools.sessionChecks, FollowTools.attention,
        ReviewReadTools.sessionChanges, ReviewReadTools.sessionDiff, ReviewReadTools.readArtifact,
        PlanTools.readBoard, SelfReadTools.readDecision, SelfReadTools.listIdeas, SelfReadTools.budget,
    ]

    /// The tools a briefing is offered (assistant plan A14): what needs the user, the board, the
    /// sessions and its own spending. Read tools that need no project, so a briefing never
    /// reads a project's files.
    static let briefingTools: Set<String> = [
        FollowTools.attention, PlanTools.readBoard, AppReadTools.listSessions, SelfReadTools.budget,
    ]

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
        let schema: [String: JSONValue] = [
            "type": .string("object"),
            "properties": .object(properties),
            "additionalProperties": .bool(false),
        ]
        return .object(required.isEmpty ? schema : schema.withValue(.array(required.map(JSONValue.string)), forKey: "required"))
    }

    /// A session id field, shared by every tool that takes one.
    static let sessionIdField = string("From list_sessions")
}

/// What one tool call came to.
enum ToolOutcome: Equatable, Sendable {
    /// Untrusted text for the model (fenced by the caller).
    case text(String)
    case refused(String)
    /// A valid proposal: kept for the reply, shown to the user as a card.
    case proposal(ThreadAction)
}

import Foundation
import MCProtocol

/// One row of the conversation as the session view draws it. The store derives rows from
/// `TimelineItem`s; consecutive tool calls share one `tools` strip, whose id is its first
/// call's item id so it stays stable while later calls join or finish. A call made under
/// another (a subagent's work under its Task call) is one of that call's `children`, not a
/// capsule of its own.
public enum TimelineRow: Hashable, Sendable, Identifiable {
    case user(id: String, at: Date, text: String)
    case assistant(id: String, at: Date, text: String)
    case tools(id: String, calls: [ToolCallRow])
    /// What happened to the session rather than what was said: interrupted, compacted,
    /// resumed, handed to the terminal. A thin centred line; `text` is sanitized.
    case notice(id: String, at: Date, text: String)

    public var id: String {
        switch self {
        case .user(let id, _, _), .assistant(let id, _, _), .tools(let id, _), .notice(let id, _, _): id
        }
    }
}

/// A tool call ready to draw: every string sanitized and bounded.
public struct ToolCallRow: Hashable, Sendable, Identifiable {
    public enum Limits {
        public static let name = 64
        public static let summary = 200
        public static let detail = 4_096
        public static let path = 160
    }

    /// The call's `toolUseId`.
    public let id: String
    public let name: String
    /// One line: the command, the file path, the pattern.
    public let summary: String
    /// Hidden scalars made visible, lines kept (`CardText.revealLines`).
    public let detail: String?
    public let status: ToolCall.Status
    public let durationMs: Int?
    public let filePath: String?
    public let linesAdded: Int?
    public let linesRemoved: Int?
    /// The SF Symbol for this tool.
    public let symbol: String
    /// An `AskUserQuestion` call: what Claude asked and what the user answered, drawn as
    /// the exchange instead of a capsule.
    public let question: QuestionCardModel?
    /// The user changed the call's input before it ran ("edited").
    public let isEdited: Bool
    /// A subagent call: the tokens its subagent used, as the host last reported.
    public let tokens: Int?
    /// The calls made under this one (a subagent's work), oldest first, one level deep.
    public let children: [ToolCallRow]
    /// Older calls made under this one that the store counts and no longer keeps
    /// (`TimelineStore.Limits.childrenPerCall`).
    public let hiddenChildren: Int
    /// How many of those had failed when the store forgot them.
    public let hiddenFailed: Int

    /// This call and every call made under it, kept or only counted.
    public var stepCount: Int {
        1 + children.count + hiddenChildren
    }

    public init(_ call: ToolCall, children: [ToolCallRow] = [], hiddenChildren: Int = 0, hiddenFailed: Int = 0) {
        id = call.toolUseId
        name = CardText.plain(call.name, maxLength: Limits.name)
        summary = CardText.plain(call.summary, maxLength: Limits.summary)
        detail = call.detail.map { CardText.revealLines($0, maxLength: Limits.detail).text }
        status = call.status
        durationMs = call.durationMs.map { max(0, $0) }
        filePath = call.filePath.map { CardText.plain($0, maxLength: Limits.path) }
        linesAdded = call.linesAdded.map { max(0, $0) }
        linesRemoved = call.linesRemoved.map { max(0, $0) }
        symbol = Self.symbol(for: call.name)
        question = call.question.map(QuestionCardModel.init)
        isEdited = call.userModified == true
        tokens = TokenCount.valid(call.tokens)
        self.children = children
        self.hiddenChildren = max(0, hiddenChildren)
        self.hiddenFailed = min(max(0, hiddenFailed), self.hiddenChildren)
    }

    static let fallbackSymbol = "wrench.and.screwdriver"

    private static let symbols: [String: String] = [
        "Bash": "terminal",
        "Read": "doc.text",
        "Edit": "pencil", "Write": "pencil", "MultiEdit": "pencil", "NotebookEdit": "pencil",
        "Grep": "magnifyingglass", "Glob": "magnifyingglass",
        "WebFetch": "globe", "WebSearch": "globe",
        "Task": "person.2", "Agent": "person.2", "Agents": "person.2",
    ]

    /// Known tools by name, any `mcp__…` tool a puzzle piece, everything else a wrench.
    static func symbol(for name: String) -> String {
        if let known = symbols[name] { return known }
        return name.hasPrefix("mcp__") ? "puzzlepiece" : fallbackSymbol
    }
}

/// The Now card's model: the newest plan's progress and its active step.
public struct NowModel: Hashable, Sendable {
    public static let titleLimit = 120

    /// The plan's steps, titles sanitized.
    public let steps: [PlanStep]
    public let doneCount: Int
    public let total: Int
    /// The first active step's title, if any step is active.
    public let activeTitle: String?
    /// `doneCount / total`; 0 for an empty or missing plan.
    public let fraction: Double

    public init(plan: [PlanStep]?) {
        let steps = (plan ?? []).map {
            PlanStep(title: CardText.plain($0.title, maxLength: Self.titleLimit), state: $0.state)
        }
        let done = steps.filter { $0.state == .done }.count
        self.steps = steps
        doneCount = done
        total = steps.count
        activeTitle = steps.first { $0.state == .active }?.title
        fraction = steps.isEmpty ? 0 : Double(done) / Double(steps.count)
    }
}

/// Where a session's timeline stands.
public enum TimelineLoadState: Hashable, Sendable {
    /// Not watched.
    case idle
    /// Watch sent, nothing back yet.
    case loading
    case ready
    /// The host can't serve this timeline; the message says why (sanitized by the store).
    case unavailable(String)
    /// The session is gone; the rows stay read-only.
    case ended
}

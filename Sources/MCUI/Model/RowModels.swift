import Foundation
import MCProtocol

/// A pending decision, sanitized once when it arrives so views only format.
public struct DecisionCardModel: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let sessionId: String
    public let headline: String
    /// "Bash · why it needs you".
    public let summary: String
    public let toolLabel: String
    /// The command or path, every hidden scalar shown as a visible token.
    public let detail: RevealedText
    /// The same, cut short for the menu bar.
    public let inlineDetail: RevealedText
    /// Every line of the detail, hidden scalars as tokens, for the opened well.
    public let fullDetail: RevealedText
    /// The card's well cannot show the whole request (cut or hidden characters): it must be
    /// opened before Approve is offered.
    public let needsFullView: Bool
    /// The host cut the detail: the whole request cannot be seen here, so it is never approved.
    public let hostTruncated: Bool
    /// True for shell commands, which get a `$` prompt in the well.
    public let showsPrompt: Bool
    /// What the request asks beyond its detail, drawn as chips under the well.
    public let notes: [String]
    public let projectName: String
    public let sessionName: String
    public let createdAt: Date
    /// Claude's `AskUserQuestion`: drawn as a question card, answered, never approved.
    public var question: QuestionCardModel?
    /// A plan or a form: approved on its own card only, where it is shown in full.
    public let decidedOnItsCard: Bool
    let searchKey: String

    /// One-click approval outside the inbox is only offered when the whole command
    /// fits in the menu bar and nothing in it was hidden, and never for a plan or a form.
    public var canApproveInline: Bool {
        // The menu bar has no room for notes, and nothing is approved that is not shown.
        !decidedOnItsCard && !inlineDetail.truncated && !inlineDetail.hadHiddenCharacters && !hostTruncated
            && !fullDetail.truncated && notes.isEmpty
    }
}

/// The sanitized, session-independent part of a card, cached per record.
struct SanitizedDecision: Equatable {
    let record: DecisionRecord
    let headline: String
    let summary: String
    let toolLabel: String
    let detail: RevealedText
    let inlineDetail: RevealedText
    let fullDetail: RevealedText
    let question: QuestionCardModel?
    /// The record's notes when every one of them can be shown as sent; else none, and the
    /// card is then never approved.
    let notes: [String]
    let notesShown: Bool

    static let maxNotes = 8
    static let maxNoteLength = 64

    init(_ record: DecisionRecord) {
        self.record = record
        let shown = record.notes.prefix(Self.maxNotes).map { CardText.plain($0, maxLength: Self.maxNoteLength) }
        notesShown = shown == record.notes && !shown.contains("")
        notes = notesShown ? shown : []
        question = record.question.map(QuestionCardModel.init)
        let tool = CardText.plain(record.toolName, maxLength: AppModel.Limits.tool)
        headline = CardText.plain(record.headline, maxLength: AppModel.Limits.headline)
        let why = record.ruleReason.map { "Why: " + CardText.plain($0, maxLength: AppModel.Limits.summary) }
        let reason = record.reason.map { CardText.plain($0, maxLength: AppModel.Limits.summary) }
        summary = ([tool] + [why, reason].compactMap { $0 }.filter { !$0.isEmpty }).joined(separator: " · ")
        toolLabel = tool.uppercased()
        detail = CardText.reveal(record.detail, maxLength: AppModel.Limits.detail)
        inlineDetail = CardText.reveal(record.detail, maxLength: AppModel.Limits.inlineDetail)
        fullDetail = CardText.revealLines(record.detail, maxLength: AppModel.Limits.fullDetail)
    }

    /// Approve needs the opened well when the card's own well hides anything.
    var needsFullView: Bool {
        detail.truncated || detail.hadHiddenCharacters
    }

    /// Never approvable here: the host cut the detail, or even the full view is cut. A
    /// question is answered, never approved.
    var unapprovable: Bool {
        record.detailTruncated || fullDetail.truncated || record.toolName == QuestionLimits.toolName || !notesShown
    }
}

public struct SessionRowModel: Identifiable, Equatable, Sendable {
    public let id: String
    /// What the session is called, sanitized, for display only: the name the user gave it
    /// (`title`), else its tmux name (`handle`).
    public let name: String
    /// The name the user gave it (W4-NAME), sanitized; nil when it has none.
    public let title: String?
    /// Its tmux name (`atelier-7f3a2c`), sanitized, for display only.
    public let handle: String
    /// Exactly as the host sent it: what the live view validates and attaches to,
    /// so a name that sanitizing would change is refused rather than rewritten.
    public let rawName: String
    public let projectName: String
    public let projectPath: String
    public let task: String
    public let status: SessionStatus
    public let lastActivity: Date
    public let agent: AgentKind
    public let permissionMode: PermissionMode
    /// The agent's model as its status line names it, sanitized; nil until reported.
    public let modelName: String?
    /// How much of the context window is used (0…1); nil until reported.
    public let contextUsed: Double?
    /// The host cannot drive what the session shows (an unknown dialog, or Codex before its
    /// first hook): the user has to answer it in the terminal.
    public let needsTerminal: Bool
    /// What the session runs in the background (Claude), sanitized; empty when none.
    public let backgroundTasks: [BackgroundTaskRow]

    init(_ session: SessionInfo) {
        id = session.id
        handle = CardText.plain(session.name, maxLength: AppModel.Limits.name)
        let title = session.title.map { CardText.plain($0, maxLength: SessionTitle.maxLength) }
        self.title = title?.isEmpty == false ? title : nil
        name = self.title ?? handle
        rawName = session.name
        projectName = CardText.projectName(session.projectPath)
        projectPath = session.projectPath
        task = session.task.map { CardText.plain($0, maxLength: AppModel.Limits.task) } ?? ""
        status = session.status
        lastActivity = session.lastActivity
        agent = session.agent
        permissionMode = session.permissionMode
        modelName = Self.modelName(session.model)
        contextUsed = Self.contextUsed(percent: session.contextUsedPercent)
        needsTerminal = session.needsTerminal == true
        backgroundTasks = (session.backgroundTasks ?? []).map(BackgroundTaskRow.init)
    }

    /// Idle, with work running in the background the agent continues from: shown as such,
    /// never as finished.
    public var showsBackground: Bool {
        status == .idle && !backgroundTasks.isEmpty
    }

    /// The host's model name for display, or nil when nothing printable is left of it.
    static func modelName(_ raw: String?) -> String? {
        let name = raw.map { CardText.plain($0, maxLength: AppModel.Limits.modelName) } ?? ""
        return name.isEmpty ? nil : name
    }

    /// The host's 0…100 percentage as a 0…1 fraction; nil when it is not a finite number.
    static func contextUsed(percent: Double?) -> Double? {
        guard let percent, percent.isFinite else { return nil }
        return min(1, max(0, percent / 100))
    }

    /// Only an agent at work (or waiting on you) has something to interrupt.
    public var canInterrupt: Bool {
        status == .working || status == .waitingOnMe
    }

    /// For lists that already sit under the project: the name the user gave it, else the
    /// tmux name without the project's prefix (`shortHandle`). Display only.
    public var shortName: String {
        title ?? shortHandle
    }

    /// The tmux name without its project's prefix (`atelier-7f3a` → `7f3a`). Display only.
    public var shortHandle: String {
        let prefix = projectName + "-"
        guard handle.hasPrefix(prefix), handle.count > prefix.count else { return handle }
        return String(handle.dropFirst(prefix.count))
    }
}

/// One background task of a session, sanitized once.
public struct BackgroundTaskRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: BackgroundTaskInfo.Kind
    /// The command or the agent's description, single line.
    public let summary: String

    init(_ task: BackgroundTaskInfo) {
        id = task.id
        kind = task.kind
        summary = CardText.plain(task.summary, maxLength: AppModel.Limits.summary)
    }
}

/// Sessions of one project, for the board.
public struct SessionGroup: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let sessions: [SessionRowModel]
}

/// One entry of the "Decided for you" feed: a decision a rule or the host made, never the user.
public struct DecidedRowModel: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let headline: String
    public let summary: String
    public let status: DecisionStatus
    public let decidedBy: String
    public let decidedAt: Date

    init(_ record: DecisionRecord) {
        let sanitized = SanitizedDecision(record)
        id = record.id
        headline = sanitized.headline
        summary = sanitized.summary
        status = record.status
        decidedBy = Self.label(record.decidedBy)
        decidedAt = record.decidedAt ?? record.createdAt
    }

    /// Decided without the user: by a rule, or by the host (a request that expired).
    static func isAutomatic(_ decidedBy: DecidedBy?) -> Bool {
        switch decidedBy {
        case .rule, nil: true
        case .user, .phone: false
        }
    }

    private static func label(_ decidedBy: DecidedBy?) -> String {
        switch decidedBy {
        case .rule(let name): "rule · " + CardText.plain(name, maxLength: AppModel.Limits.name)
        case .user: "you"
        case .phone: "you · phone"
        case nil: "host"
        }
    }
}

public struct SidebarProject: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let isWaiting: Bool
    /// Its sessions, in the board's order (waiting first), regardless of the search.
    public let sessions: [SessionRowModel]

    /// Sessions that have not finished or failed.
    public var liveCount: Int {
        sessions.filter { $0.status != .done && $0.status != .errored }.count
    }
}

/// A project in the New session panel, sanitized for display. `id` is the raw path sent to the host.
public struct ProjectChoiceModel: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let path: String
    /// False for a project folder without git (shown with a "no git" tag).
    public var hasGit = true
}

public struct Toast: Identifiable, Equatable, Sendable {
    public enum Kind: Sendable {
        case conflict, error, info
    }

    public let id: UUID
    public let kind: Kind
    public let message: String
    /// The toast offers Undo for the action it holds back (`AppModel.showUndoToast`).
    public var canUndo = false
}

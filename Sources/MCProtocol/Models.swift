import Foundation

public enum SessionStatus: String, Codable, Sendable {
    case working, waitingOnMe, idle, done, errored
    /// The Studio or the host restarted while the session ran: its agent is gone, but its
    /// conversation can be resumed (`ClientMessage.resumeSession`).
    case interrupted
    /// A status from a newer host; shown neutrally.
    case unknown

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// The coding agent running in a session.
public enum AgentKind: String, Codable, Sendable, CaseIterable {
    case claude, codex
    /// An agent from a newer host; shown neutrally.
    case unknown

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// How a session's agent asks for permission. A mode this version does not know decodes
/// as `.rules`, the mode that asks the most.
public enum PermissionMode: String, Codable, Sendable, CaseIterable {
    /// Our hook and rules engine decide; risky actions come to the inbox.
    case rules
    /// The agent accepts file edits itself; everything else goes through the rules.
    case acceptEdits
    /// The agent reads and plans, and asks before it changes anything (protocol version 3).
    case plan
    /// The agent runs everything without asking: nothing reaches the inbox.
    case bypass

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .rules
    }
}

/// What drives a session's conversation: the agent's structured protocol, or the agent's own
/// TUI in a terminal the user opened ("Open in terminal"). Never both. A drive this version
/// does not know decodes as `.structured`.
public enum SessionDrive: String, Codable, Sendable {
    case structured, terminal

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .structured
    }
}

/// Why a session runs with less than its mode allows.
public enum SessionRestriction: String, Codable, Sendable {
    /// Codex does not trust the folder yet: it reads only, and asks before every change.
    case untrustedFolder
}

/// A question an agent asks before it works in a folder, which only the user may answer:
/// accepting it lets the folder's own hooks, MCP servers and permission rules run.
public enum TrustPrompt: String, Codable, Sendable, Hashable {
    /// "Do you trust this folder?" (Claude Code, Codex).
    case folder
    /// "Hooks need review" (Codex).
    case hooks
}

public struct SessionInfo: Codable, Sendable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let projectPath: String
    public let status: SessionStatus
    public let lastActivity: Date
    public let task: String?
    public let agent: AgentKind
    public let permissionMode: PermissionMode
    /// `true` when the session seems stuck on a screen the host does not recognise, so the
    /// user should look at its terminal. `nil` (omitted on the wire) otherwise, and from a
    /// host that predates it.
    public let needsTerminal: Bool?
    /// The model's display name from the agent's status line (`Opus 5.5`), if reported.
    public let model: String?
    /// How much of the context window is used, 0...100, if reported.
    public let contextUsedPercent: Double?
    /// The session's cost estimate in US dollars (a list-price estimate on a subscription).
    public let costUSD: Double?
    /// The trust question the session's agent is showing, which the host never answers by
    /// itself. `nil` (omitted on the wire) when there is none, and from a host that
    /// predates it.
    public let trustPrompt: TrustPrompt?
    /// What the session started in the background and has not heard the end of (Claude
    /// only). `nil` (omitted on the wire) when there is none, when the host cannot tell,
    /// and from a host that predates it.
    public let backgroundTasks: [BackgroundTaskInfo]?
    /// The name the user gave the session (W4-NAME), shown instead of `name` wherever the
    /// session appears. `name` stays the tmux name, never derived from it. `nil` (omitted on
    /// the wire) when there is none, and from a host that predates it.
    public let title: String?
    /// What drives the conversation. `nil` (omitted on the wire) from a host that predates
    /// structured sessions.
    public let drive: SessionDrive?
    /// Why the session runs with less than its mode allows. `nil` (omitted on the wire) when
    /// nothing restricts it, and from a host that predates it.
    public let restriction: SessionRestriction?

    public init(
        id: String,
        name: String,
        projectPath: String,
        status: SessionStatus,
        lastActivity: Date,
        task: String?,
        agent: AgentKind = .claude,
        permissionMode: PermissionMode = .rules,
        needsTerminal: Bool? = nil,
        model: String? = nil,
        contextUsedPercent: Double? = nil,
        costUSD: Double? = nil,
        trustPrompt: TrustPrompt? = nil,
        backgroundTasks: [BackgroundTaskInfo]? = nil,
        title: String? = nil,
        drive: SessionDrive? = nil,
        restriction: SessionRestriction? = nil
    ) {
        self.id = id
        self.name = name
        self.projectPath = projectPath
        self.status = status
        self.lastActivity = lastActivity
        self.task = task
        self.agent = agent
        self.permissionMode = permissionMode
        self.needsTerminal = needsTerminal
        self.model = model
        self.contextUsedPercent = contextUsedPercent
        self.costUSD = costUSD
        self.trustPrompt = trustPrompt
        self.backgroundTasks = backgroundTasks
        self.title = title
        self.drive = drive
        self.restriction = restriction
    }

    /// The same session in another status.
    public func with(status: SessionStatus, lastActivity: Date) -> SessionInfo {
        SessionInfo(
            id: id, name: name, projectPath: projectPath, status: status, lastActivity: lastActivity,
            task: task, agent: agent, permissionMode: permissionMode, needsTerminal: needsTerminal,
            model: model, contextUsedPercent: contextUsedPercent, costUSD: costUSD, trustPrompt: trustPrompt,
            backgroundTasks: backgroundTasks, title: title, drive: drive, restriction: restriction
        )
    }

    /// The same session with the needs-terminal flag set (`true`) or cleared (`nil`).
    public func with(needsTerminal: Bool?) -> SessionInfo {
        SessionInfo(
            id: id, name: name, projectPath: projectPath, status: status, lastActivity: lastActivity,
            task: task, agent: agent, permissionMode: permissionMode, needsTerminal: needsTerminal,
            model: model, contextUsedPercent: contextUsedPercent, costUSD: costUSD, trustPrompt: trustPrompt,
            backgroundTasks: backgroundTasks, title: title, drive: drive, restriction: restriction
        )
    }

    /// The same session with other background work (`nil`: none, or unknown).
    public func with(backgroundTasks: [BackgroundTaskInfo]?) -> SessionInfo {
        SessionInfo(
            id: id, name: name, projectPath: projectPath, status: status, lastActivity: lastActivity,
            task: task, agent: agent, permissionMode: permissionMode, needsTerminal: needsTerminal,
            model: model, contextUsedPercent: contextUsedPercent, costUSD: costUSD, trustPrompt: trustPrompt,
            backgroundTasks: backgroundTasks, title: title, drive: drive, restriction: restriction
        )
    }

    /// The same session showing a trust question (or, with `nil`, none).
    public func with(trustPrompt: TrustPrompt?) -> SessionInfo {
        SessionInfo(
            id: id, name: name, projectPath: projectPath, status: status, lastActivity: lastActivity,
            task: task, agent: agent, permissionMode: permissionMode, needsTerminal: needsTerminal,
            model: model, contextUsedPercent: contextUsedPercent, costUSD: costUSD, trustPrompt: trustPrompt,
            backgroundTasks: backgroundTasks, title: title, drive: drive, restriction: restriction
        )
    }

    /// The same session with another name from the user (`nil`: none).
    public func with(title: String?) -> SessionInfo {
        SessionInfo(
            id: id, name: name, projectPath: projectPath, status: status, lastActivity: lastActivity,
            task: task, agent: agent, permissionMode: permissionMode, needsTerminal: needsTerminal,
            model: model, contextUsedPercent: contextUsedPercent, costUSD: costUSD, trustPrompt: trustPrompt,
            backgroundTasks: backgroundTasks, title: title, drive: drive, restriction: restriction
        )
    }

    /// The same session driven another way (`nil`: as a host that predates it reports).
    public func with(drive: SessionDrive?) -> SessionInfo {
        SessionInfo(
            id: id, name: name, projectPath: projectPath, status: status, lastActivity: lastActivity,
            task: task, agent: agent, permissionMode: permissionMode, needsTerminal: needsTerminal,
            model: model, contextUsedPercent: contextUsedPercent, costUSD: costUSD, trustPrompt: trustPrompt,
            backgroundTasks: backgroundTasks, title: title, drive: drive, restriction: restriction
        )
    }

    /// The same session with another restriction (`nil`: none).
    public func with(restriction: SessionRestriction?) -> SessionInfo {
        SessionInfo(
            id: id, name: name, projectPath: projectPath, status: status, lastActivity: lastActivity,
            task: task, agent: agent, permissionMode: permissionMode, needsTerminal: needsTerminal,
            model: model, contextUsedPercent: contextUsedPercent, costUSD: costUSD, trustPrompt: trustPrompt,
            backgroundTasks: backgroundTasks, title: title, drive: drive, restriction: restriction
        )
    }

    /// What people read: the user's name for it, else the tmux name.
    public var displayName: String {
        title ?? name
    }

    /// The same session with other status line values.
    public func with(model: String?, contextUsedPercent: Double?, costUSD: Double?) -> SessionInfo {
        SessionInfo(
            id: id, name: name, projectPath: projectPath, status: status, lastActivity: lastActivity,
            task: task, agent: agent, permissionMode: permissionMode, needsTerminal: needsTerminal,
            model: model, contextUsedPercent: contextUsedPercent, costUSD: costUSD, trustPrompt: trustPrompt,
            backgroundTasks: backgroundTasks, title: title, drive: drive, restriction: restriction
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, projectPath, status, lastActivity, task, agent, permissionMode, needsTerminal
        case model, contextUsedPercent, costUSD, trustPrompt, backgroundTasks, title, drive, restriction
    }

    /// A peer that predates `agent` omits it; its sessions are Claude's. An agent or status
    /// this version does not know decodes as `.unknown`. A peer that predates
    /// `permissionMode` omits it; its sessions ask through the rules. `needsTerminal` is
    /// optional and a value that is not a boolean reads as absent. The status line values
    /// are optional and only informative: missing or malformed ones decode as `nil`, as
    /// does a `trustPrompt` that is missing, malformed or unknown. `drive` and `restriction`
    /// are absent from a host that predates them: a malformed one reads as absent, an unknown
    /// drive as `.structured` and an unknown restriction as none.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        projectPath = try container.decode(String.self, forKey: .projectPath)
        status = try container.decode(SessionStatus.self, forKey: .status)
        lastActivity = try container.decode(Date.self, forKey: .lastActivity)
        task = try container.decodeIfPresent(String.self, forKey: .task)
        agent = try container.decodeIfPresent(AgentKind.self, forKey: .agent) ?? .claude
        permissionMode = try container.decodeIfPresent(PermissionMode.self, forKey: .permissionMode) ?? .rules
        needsTerminal = (try? container.decodeIfPresent(Bool.self, forKey: .needsTerminal)) ?? nil
        model = try? container.decodeIfPresent(String.self, forKey: .model)
        contextUsedPercent = try? container.decodeIfPresent(Double.self, forKey: .contextUsedPercent)
        costUSD = try? container.decodeIfPresent(Double.self, forKey: .costUSD)
        // A question this version does not know, or a value that is not text, reads as none.
        trustPrompt = ((try? container.decodeIfPresent(String.self, forKey: .trustPrompt)) ?? nil)
            .flatMap(TrustPrompt.init(rawValue:))
        backgroundTasks = Self.decodeBackgroundTasks(from: container, forKey: .backgroundTasks)
        // Only informative: a missing, malformed or empty name reads as none.
        title = ((try? container.decodeIfPresent(String.self, forKey: .title)) ?? nil).flatMap { $0.isEmpty ? nil : $0 }
        drive = (try? container.decodeIfPresent(SessionDrive.self, forKey: .drive)) ?? nil
        restriction = ((try? container.decodeIfPresent(String.self, forKey: .restriction)) ?? nil)
            .flatMap(SessionRestriction.init(rawValue:))
    }
}

public enum Verdict: String, Codable, Sendable {
    case allow, deny
}

public enum DecisionStatus: String, Codable, Sendable {
    case pending, allowed, denied, expired
}

/// How far an approval reaches: this request only, or every like request of the session
/// (only when the agent offered that, `DecisionRecord.offersSessionScope`). A scope this
/// version does not know decodes as `.once`, the narrowest.
public enum DecisionScope: String, Codable, Sendable {
    case once, session

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .once
    }
}

public enum DecidedBy: Codable, Sendable, Hashable {
    case rule(String)
    case user
    /// The user, through a signed one-tap action on a phone push (protocol version 2).
    case phone
}

public struct DecisionRecord: Codable, Sendable, Identifiable, Hashable {
    public let id: UUID
    public let sessionId: String
    public let requestId: String
    public let toolName: String
    public let headline: String
    public let detail: String
    public let status: DecisionStatus
    public let decidedBy: DecidedBy?
    /// The user's message (a deny reply) or why the host expired it.
    public let reason: String?
    public let createdAt: Date
    public let decidedAt: Date?
    /// Why the rules asked the user: the escalate rule (`git push`, `edit outside project`)
    /// or `HostEngine`'s "not covered by rules". `nil` for rule-allowed records.
    public let ruleReason: String?
    /// The host cut `detail`: the user cannot see the whole request, so it is never approved.
    public let detailTruncated: Bool
    /// Claude's `AskUserQuestion`, parsed: answered with `ClientMessage.answerQuestion`,
    /// never approved. `nil` for every other tool, and from a host that predates it.
    public let question: QuestionPrompt?
    /// The plan the agent wants approved (`ExitPlanMode`), as Markdown source: untrusted
    /// text. `nil` for every other request, and from a host that predates it.
    public let plan: String?
    /// What an MCP server asks the user to fill in or open (an elicitation). `nil` for every
    /// other request, and from a host that predates it.
    public let form: FormPrompt?
    /// The agent offered "for this session": `ClientMessage.decide` may carry `.session`.
    public let offersSessionScope: Bool
    /// What the request asks beyond its `detail`, in the host's own words: for a command,
    /// what changes how it runs ("in background", "timeout 600 s", "sandbox disabled").
    /// Drawn apart from the detail, and part of what an approval approves. Empty for most
    /// requests, and from a host that predates it.
    public let notes: [String]

    public init(
        id: UUID,
        sessionId: String,
        requestId: String,
        toolName: String,
        headline: String,
        detail: String,
        status: DecisionStatus,
        decidedBy: DecidedBy?,
        reason: String?,
        createdAt: Date,
        decidedAt: Date?,
        ruleReason: String? = nil,
        detailTruncated: Bool = false,
        question: QuestionPrompt? = nil,
        plan: String? = nil,
        form: FormPrompt? = nil,
        offersSessionScope: Bool = false,
        notes: [String] = []
    ) {
        self.id = id
        self.sessionId = sessionId
        self.requestId = requestId
        self.toolName = toolName
        self.headline = headline
        self.detail = detail
        self.status = status
        self.decidedBy = decidedBy
        self.reason = reason
        self.createdAt = createdAt
        self.decidedAt = decidedAt
        self.ruleReason = ruleReason
        self.detailTruncated = detailTruncated
        self.question = question
        self.plan = plan
        self.form = form
        self.offersSessionScope = offersSessionScope
        self.notes = notes
    }

    /// The same record with the question's answers (or without its question).
    public func with(question: QuestionPrompt?) -> DecisionRecord {
        DecisionRecord(
            id: id, sessionId: sessionId, requestId: requestId, toolName: toolName, headline: headline,
            detail: detail, status: status, decidedBy: decidedBy, reason: reason, createdAt: createdAt,
            decidedAt: decidedAt, ruleReason: ruleReason, detailTruncated: detailTruncated, question: question,
            plan: plan, form: form, offersSessionScope: offersSessionScope, notes: notes)
    }

    private enum CodingKeys: String, CodingKey {
        case id, sessionId, requestId, toolName, headline, detail, status, decidedBy, reason, createdAt, decidedAt
        case ruleReason, detailTruncated, question, plan, form, offersSessionScope, notes
    }

    /// A record from a host that predates `ruleReason` and `detailTruncated` has neither;
    /// a question that does not decode reads as none. So do a plan and a form, and a record
    /// from a host that predates `offersSessionScope` (or sends something odd) offers none.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        sessionId = try container.decode(String.self, forKey: .sessionId)
        requestId = try container.decode(String.self, forKey: .requestId)
        toolName = try container.decode(String.self, forKey: .toolName)
        headline = try container.decode(String.self, forKey: .headline)
        detail = try container.decode(String.self, forKey: .detail)
        status = try container.decode(DecisionStatus.self, forKey: .status)
        decidedBy = try container.decodeIfPresent(DecidedBy.self, forKey: .decidedBy)
        reason = try container.decodeIfPresent(String.self, forKey: .reason)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        decidedAt = try container.decodeIfPresent(Date.self, forKey: .decidedAt)
        ruleReason = try container.decodeIfPresent(String.self, forKey: .ruleReason)
        detailTruncated = try container.decodeIfPresent(Bool.self, forKey: .detailTruncated) ?? false
        question = (try? container.decodeIfPresent(QuestionPrompt.self, forKey: .question)) ?? nil
        plan = (try? container.decodeIfPresent(String.self, forKey: .plan)) ?? nil
        form = (try? container.decodeIfPresent(FormPrompt.self, forKey: .form)) ?? nil
        offersSessionScope = (try? container.decodeIfPresent(Bool.self, forKey: .offersSessionScope)) ?? false
        notes = (try? container.decodeIfPresent([String].self, forKey: .notes)) ?? []
    }
}

public struct ProjectInfo: Codable, Sendable, Hashable {
    public let name: String
    public let path: String
    /// The SHA-256 of the project's logo (`ProjectLogo.hash`), when it has one. Absent from
    /// a host that predates logos.
    public let logoHash: String?
    /// False for a project folder that is not a git repository (W4-ROOTS): it runs sessions,
    /// but the git features (Git panel, review, worktrees) are not offered. Absent (nil)
    /// from a host that predates it, whose projects are all repositories.
    public let hasGit: Bool?

    public init(name: String, path: String, logoHash: String? = nil, hasGit: Bool? = nil) {
        self.name = name
        self.path = path
        self.logoHash = logoHash
        self.hasGit = hasGit
    }

    /// Whether the git features apply: true unless the host says it is not a repository.
    public var isGitRepository: Bool { hasGit != false }
}

/// The client's view of its link to the host.
public enum ConnectionState: Equatable, Sendable {
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case failed(String)
}

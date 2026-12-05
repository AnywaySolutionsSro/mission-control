import Foundation

/// The supervisor's view of one project: a summary, ideas and a discussion thread. All text
/// here was written by a model reading untrusted repository content and transcripts:
/// clients sanitize it before display and never interpret it as markup or commands.
public struct ProjectSummary: Codable, Sendable, Hashable {
    public let projectPath: String
    public let generatedAt: Date
    /// The git HEAD the summary was made from, when known.
    public let headSha: String?
    /// Markdown source, bounded by the host (≤ 16 KiB).
    public let body: String

    public init(projectPath: String, generatedAt: Date, headSha: String?, body: String) {
        self.projectPath = projectPath
        self.generatedAt = generatedAt
        self.headSha = headSha
        self.body = body
    }
}

public struct SupervisorIdea: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable, Hashable {
        case idea, recommendation, opinion, question
    }

    public enum Status: String, Codable, Sendable, Hashable {
        case new, accepted, dismissed, snoozed, discussing
    }

    public let id: UUID
    public let projectPath: String
    public let kind: Kind
    /// One line, ≤ 120 characters.
    public let title: String
    /// Markdown, ≤ 4 KiB.
    public let rationale: String
    /// The prompt a new session would start with if the idea is accepted (≤ 4 KiB).
    public let proposedPrompt: String?
    /// The supervisor thinks a decision about business logic is involved: shown badged.
    public let businessLogic: Bool
    public let status: Status
    public let createdAt: Date
    /// The session the user started from this idea, as the host recorded it (W4-FIX).
    /// Absent from older hosts, and a malformed one reads as none.
    public let started: ProposalStart?

    public init(
        id: UUID, projectPath: String, kind: Kind, title: String, rationale: String,
        proposedPrompt: String?, businessLogic: Bool, status: Status, createdAt: Date, started: ProposalStart? = nil
    ) {
        self.id = id
        self.projectPath = projectPath
        self.kind = kind
        self.title = title
        self.rationale = rationale
        self.proposedPrompt = proposedPrompt
        self.businessLogic = businessLogic
        self.status = status
        self.createdAt = createdAt
        self.started = started
    }

    private enum CodingKeys: String, CodingKey {
        case id, projectPath, kind, title, rationale, proposedPrompt, businessLogic, status, createdAt, started
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        projectPath = try container.decode(String.self, forKey: .projectPath)
        kind = try container.decode(Kind.self, forKey: .kind)
        title = try container.decode(String.self, forKey: .title)
        rationale = try container.decode(String.self, forKey: .rationale)
        proposedPrompt = try container.decodeIfPresent(String.self, forKey: .proposedPrompt)
        businessLogic = try container.decode(Bool.self, forKey: .businessLogic)
        status = try container.decode(Status.self, forKey: .status)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        started = (try? container.decodeIfPresent(ProposalStart.self, forKey: .started)) ?? nil
    }
}

public struct ThreadMessage: Codable, Sendable, Hashable, Identifiable {
    public enum Role: String, Codable, Sendable, Hashable {
        case user, supervisor
    }

    public let id: UUID
    public let projectPath: String
    public let role: Role
    /// Markdown for the supervisor, literal text for the user; ≤ 16 KiB.
    public let body: String
    public let at: Date
    /// The idea this message discusses, if any.
    public let ideaId: UUID?
    /// Something the supervisor proposes the user do from this message (a session to
    /// start). Only a proposal: nothing happens until the user acts on it. `nil` from a
    /// host that predates it, and for an action this version does not know.
    public let action: ThreadAction?
    /// What the user was looking at when they wrote it (the global thread only; one line,
    /// `SupervisorContext.label`). Absent from older peers.
    public let contextLabel: String?
    /// The session the user started from this message's proposal (or from the idea it
    /// carries out), as the host recorded it (W4-FIX). Absent from older hosts, and a
    /// malformed one reads as none.
    public let started: ProposalStart?

    public init(
        id: UUID, projectPath: String, role: Role, body: String, at: Date, ideaId: UUID?, action: ThreadAction? = nil,
        contextLabel: String? = nil, started: ProposalStart? = nil
    ) {
        self.started = started
        self.id = id
        self.projectPath = projectPath
        self.role = role
        self.body = body
        self.at = at
        self.ideaId = ideaId
        self.action = action
        self.contextLabel = contextLabel
    }

    private enum CodingKeys: String, CodingKey {
        case id, projectPath, role, body, at, ideaId, action, contextLabel, started
    }

    /// Tolerant of the action: a malformed or unknown one reads as none, so the message
    /// itself still arrives.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        projectPath = try container.decode(String.self, forKey: .projectPath)
        role = try container.decode(Role.self, forKey: .role)
        body = try container.decode(String.self, forKey: .body)
        at = try container.decode(Date.self, forKey: .at)
        ideaId = try container.decodeIfPresent(UUID.self, forKey: .ideaId)
        let decoded = (try? container.decodeIfPresent(ThreadAction.self, forKey: .action)) ?? nil
        action = decoded == .unknown ? nil : decoded
        contextLabel = try container.decodeIfPresent(String.self, forKey: .contextLabel)
        started = (try? container.decodeIfPresent(ProposalStart.self, forKey: .started)) ?? nil
    }
}

/// What a supervisor message proposes. Encoded as `{"<case>":{...}}`; a case from a newer
/// host decodes as `.unknown` (and is never sent). Every case is only a proposal: the user's
/// click on its card is what acts, through the same request any other click would send.
public enum ThreadAction: Codable, Sendable, Hashable {
    /// Start a session in the message's project with `prompt` (≤ 4 KiB), carrying out
    /// `ideaId` when set. The user picks the permission mode; that pick is the consent.
    case startSession(ideaId: UUID?, prompt: String)
    /// Images of `projectPath`'s repository that could be its logo. The user picks one (or
    /// none); the pick sends `setProjectLogo` with the candidate's path.
    case chooseProjectLogo(projectPath: String, candidates: [ProjectLogoCandidate])
    /// Send `text` to a session, as if typed in its composer, once the user confirms.
    case replyToSession(sessionId: String, text: String)
    /// Remove these leftovers from the Studio's disk once the user confirms. The host
    /// checks each again then; what is listed here is only what it found safe earlier.
    case cleanUp(items: [HousekeepingItem])
    /// A git action (push, draft pull request, worktree removal) on `target`. The click opens
    /// the Git panel's own preview; nothing runs until the user confirms that.
    case gitAction(target: GitTarget, action: GitAction)
    /// A note for `projectPath`, saved only if the user saves it. `kind`, `reason` (why a
    /// decision was taken) and `scope` are absent from an older host and left out when nil.
    case saveNote(projectPath: String, text: String, kind: MemoryKind? = nil, reason: String? = nil, scope: MemoryScope? = nil)
    /// A control of one session (interrupt, compact, model, stop a task, resume), sent only
    /// when the user clicks. `reason` is the supervisor's own words, shown as its opinion.
    case sessionControl(sessionId: String, control: SessionControl, reason: String)
    /// A pending approval request put in front of the user, with the supervisor's suggestion
    /// (none, or a verdict) and its reason. The decision stays the user's.
    case reviewDecision(decisionId: UUID, suggestion: Verdict?, reason: String)
    /// A plan for a goal, saved to the board only if the user saves it.
    case savePlan(PlanDraft)
    /// A session described in full (`SessionBrief`), started only by the user.
    case startBrief(SessionBrief)
    /// One to `BoardLimits.batch` sessions for steps that do not depend on each other; the
    /// user picks which start.
    case startBriefs([SessionBrief])
    /// Retire a note the user saved, or replace its text, once the user confirms.
    case retireNote(noteId: UUID, reason: String, replacement: String?)
    /// A standing grant, given only by the user.
    case giveGrant(GrantDraft)
    /// A test of one of the user's hooks (the doctor, spec §15.3): `command` (with anything
    /// shaped like a secret redacted) and `source` (the config file, `~` for the home folder)
    /// are the host's, read from the config, never the model's; `sample` is the JSON the hook
    /// gets on stdin. `projectFile`: the hook comes from a project's files, not the user's
    /// settings (left out when false). The click sends only the message id
    /// (`ClientMessage.runHookTest`); the host runs the hook only if the config still has it.
    case hookTest(agent: AgentKind, event: String, command: String, source: String, sample: String, projectFile: Bool = false)
    /// A change to the agents' config the doctor proposes: one to four files, each with the
    /// host's diff. The new content stays on the host, in this message; the click sends only
    /// the message id. `backupFolder` is the name of the folder the backup goes to, in the
    /// app's `config-backups` folder. `projectPath` is the project whose files it changes;
    /// nil when it changes only the user's own files.
    case configChange(files: [ConfigFileChange], backupFolder: String, projectPath: String? = nil)
    case unknown

    fileprivate enum Case: String, CodingKey {
        case startSession, chooseProjectLogo, replyToSession, cleanUp, gitAction, saveNote, sessionControl, reviewDecision
        case savePlan, startBrief, startBriefs, retireNote, giveGrant, hookTest, configChange
    }

    fileprivate enum Fields: String, CodingKey {
        case ideaId, prompt, projectPath, candidates, sessionId, text, items, target, action, control, reason, decisionId
        case suggestion, draft, brief, briefs, noteId, replacement, grant, kind, scope
        case agent, event, command, source, sample, projectFile, files, backupFolder
    }

    public init(from decoder: any Decoder) throws {
        let keys = try decoder.singleValueContainer().decode([String: JSONValue].self).keys
        guard keys.count == 1, let kind = keys.first.flatMap(Case.init(rawValue:)) else {
            self = .unknown
            return
        }
        let fields = try decoder.container(keyedBy: Case.self).nestedContainer(keyedBy: Fields.self, forKey: kind)
        switch kind {
        case .startSession:
            self = .startSession(
                ideaId: try fields.decodeIfPresent(UUID.self, forKey: .ideaId),
                prompt: try fields.decode(String.self, forKey: .prompt))
        case .chooseProjectLogo:
            self = .chooseProjectLogo(
                projectPath: try fields.decode(String.self, forKey: .projectPath),
                candidates: try fields.decode([ProjectLogoCandidate].self, forKey: .candidates))
        case .replyToSession:
            self = .replyToSession(
                sessionId: try fields.decode(String.self, forKey: .sessionId),
                text: try fields.decode(String.self, forKey: .text))
        case .cleanUp:
            self = .cleanUp(items: try fields.decode([HousekeepingItem].self, forKey: .items))
        case .gitAction:
            self = .gitAction(
                target: try fields.decode(GitTarget.self, forKey: .target),
                action: try fields.decode(GitAction.self, forKey: .action))
        case .saveNote:
            self = try Self.saveNote(fields)
        case .sessionControl:
            self = .sessionControl(
                sessionId: try fields.decode(String.self, forKey: .sessionId),
                control: try fields.decode(SessionControl.self, forKey: .control),
                reason: try fields.decode(String.self, forKey: .reason))
        case .reviewDecision:
            self = .reviewDecision(
                decisionId: try fields.decode(UUID.self, forKey: .decisionId),
                suggestion: try fields.decodeIfPresent(Verdict.self, forKey: .suggestion),
                reason: try fields.decode(String.self, forKey: .reason))
        case .savePlan:
            self = .savePlan(try fields.decode(PlanDraft.self, forKey: .draft))
        case .startBrief:
            self = .startBrief(try fields.decode(SessionBrief.self, forKey: .brief))
        case .startBriefs:
            self = try Self.batch(fields)
        case .retireNote:
            self = try Self.retireNote(fields)
        case .giveGrant:
            self = .giveGrant(try fields.decode(GrantDraft.self, forKey: .grant))
        case .hookTest:
            self = .hookTest(
                agent: try fields.decode(AgentKind.self, forKey: .agent), event: try fields.decode(String.self, forKey: .event),
                command: try fields.decode(String.self, forKey: .command), source: try fields.decode(String.self, forKey: .source),
                sample: try fields.decode(String.self, forKey: .sample),
                projectFile: try fields.decodeIfPresent(Bool.self, forKey: .projectFile) ?? false)
        case .configChange:
            self = try Self.configChange(fields)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Case.self)
        switch self {
        case .startSession(let ideaId, let prompt):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .startSession)
            try fields.encodeIfPresent(ideaId, forKey: .ideaId)
            try fields.encode(prompt, forKey: .prompt)
        case .chooseProjectLogo(let projectPath, let candidates):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .chooseProjectLogo)
            try fields.encode(projectPath, forKey: .projectPath)
            try fields.encode(candidates, forKey: .candidates)
        case .replyToSession(let sessionId, let text):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .replyToSession)
            try fields.encode(sessionId, forKey: .sessionId)
            try fields.encode(text, forKey: .text)
        case .cleanUp(let items):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .cleanUp)
            try fields.encode(items, forKey: .items)
        case .gitAction(let target, let action):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .gitAction)
            try fields.encode(target, forKey: .target)
            try fields.encode(action, forKey: .action)
        case .saveNote(let projectPath, let text, let kind, let reason, let scope):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .saveNote)
            try fields.encode(projectPath, forKey: .projectPath)
            try fields.encode(text, forKey: .text)
            try fields.encodeIfPresent(kind, forKey: .kind)
            try fields.encodeIfPresent(reason, forKey: .reason)
            try fields.encodeIfPresent(scope, forKey: .scope)
        case .sessionControl(let sessionId, let control, let reason):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .sessionControl)
            try fields.encode(sessionId, forKey: .sessionId)
            try fields.encode(control, forKey: .control)
            try fields.encode(reason, forKey: .reason)
        case .reviewDecision(let decisionId, let suggestion, let reason):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .reviewDecision)
            try fields.encode(decisionId, forKey: .decisionId)
            try fields.encodeIfPresent(suggestion, forKey: .suggestion)
            try fields.encode(reason, forKey: .reason)
        case .savePlan(let draft):
            try Self.write(draft, .draft, in: .savePlan, to: &container)
        case .startBrief(let brief):
            try Self.write(brief, .brief, in: .startBrief, to: &container)
        case .startBriefs(let briefs):
            try Self.write(briefs, .briefs, in: .startBriefs, to: &container)
        case .retireNote(let noteId, let reason, let replacement):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .retireNote)
            try fields.encode(noteId, forKey: .noteId)
            try fields.encode(reason, forKey: .reason)
            try fields.encodeIfPresent(replacement, forKey: .replacement)
        case .giveGrant(let grant):
            try Self.write(grant, .grant, in: .giveGrant, to: &container)
        case .hookTest(let agent, let event, let command, let source, let sample, let projectFile):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .hookTest)
            try fields.encode(agent, forKey: .agent)
            try fields.encode(event, forKey: .event)
            try fields.encode(command, forKey: .command)
            try fields.encode(source, forKey: .source)
            try fields.encode(sample, forKey: .sample)
            if projectFile { try fields.encode(true, forKey: .projectFile) }
        case .configChange(let files, let backupFolder, let projectPath):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .configChange)
            try fields.encode(files, forKey: .files)
            try fields.encode(backupFolder, forKey: .backupFolder)
            try fields.encodeIfPresent(projectPath, forKey: .projectPath)
        case .unknown:
            throw EncodingError.invalidValue(
                self, .init(codingPath: encoder.codingPath, debugDescription: "an unknown action is never sent"))
        }
    }
}

/// The assistant's actions (`SupervisorAssistant.swift`) on the wire.
extension ThreadAction {
    /// A batch: one to `BoardLimits.batch` briefs. Any other number does not decode.
    fileprivate static func batch(_ fields: KeyedDecodingContainer<Fields>) throws -> ThreadAction {
        let briefs = try fields.decode([SessionBrief].self, forKey: .briefs)
        guard (1...BoardLimits.batch).contains(briefs.count) else {
            throw DecodingError.dataCorruptedError(forKey: .briefs, in: fields, debugDescription: "not one to four briefs")
        }
        return .startBriefs(briefs)
    }

    /// A reason of at most `BoardLimits.noteBytes` bytes and a replacement of 1 to
    /// `SupervisorNoteLimits.maxBytes`; anything longer does not decode.
    fileprivate static func retireNote(_ fields: KeyedDecodingContainer<Fields>) throws -> ThreadAction {
        let reason = try fields.decode(String.self, forKey: .reason)
        let replacement = try fields.decodeIfPresent(String.self, forKey: .replacement)
        guard reason.utf8.count <= BoardLimits.noteBytes,
              AssistantLimits.isOptionalText(replacement, maxBytes: SupervisorNoteLimits.maxBytes) else {
            throw DecodingError.dataCorruptedError(forKey: .reason, in: fields, debugDescription: "a retirement outside its limits")
        }
        return .retireNote(noteId: try fields.decode(UUID.self, forKey: .noteId), reason: reason, replacement: replacement)
    }

    /// A note with its optional kind, reason and scope. A reason over `BoardLimits.noteBytes`
    /// bytes does not decode.
    fileprivate static func saveNote(_ fields: KeyedDecodingContainer<Fields>) throws -> ThreadAction {
        let reason = try fields.decodeIfPresent(String.self, forKey: .reason)
        guard (reason?.utf8.count ?? 0) <= BoardLimits.noteBytes else {
            throw DecodingError.dataCorruptedError(forKey: .reason, in: fields, debugDescription: "a reason over its limit")
        }
        return .saveNote(
            projectPath: try fields.decode(String.self, forKey: .projectPath), text: try fields.decode(String.self, forKey: .text),
            kind: try fields.decodeIfPresent(MemoryKind.self, forKey: .kind), reason: reason,
            scope: try fields.decodeIfPresent(MemoryScope.self, forKey: .scope))
    }

    /// The most files one config change holds.
    public static let maxConfigFiles = 4

    /// A config change of one to `maxConfigFiles` files; any other number does not decode.
    fileprivate static func configChange(_ fields: KeyedDecodingContainer<Fields>) throws -> ThreadAction {
        let files = try fields.decode([ConfigFileChange].self, forKey: .files)
        guard (1...maxConfigFiles).contains(files.count) else {
            throw DecodingError.dataCorruptedError(forKey: .files, in: fields, debugDescription: "not one to four files")
        }
        return .configChange(
            files: files, backupFolder: try fields.decode(String.self, forKey: .backupFolder),
            projectPath: try fields.decodeIfPresent(String.self, forKey: .projectPath))
    }

    /// Writes `{"<kind>":{"<field>":value}}`.
    fileprivate static func write<Value: Encodable>(
        _ value: Value, _ field: Fields, in kind: Case, to container: inout KeyedEncodingContainer<Case>
    ) throws {
        var fields = container.nestedContainer(keyedBy: Fields.self, forKey: kind)
        try fields.encode(value, forKey: field)
    }
}

/// The supervisor's spending against its monthly API credit.
public struct SupervisorBudget: Codable, Sendable, Hashable {
    public enum State: String, Codable, Sendable, Hashable {
        /// No API key stored yet: the supervisor does nothing.
        case notConfigured
        case active
        /// Past the warning threshold: only on-demand work runs.
        case limited
        /// Past the hard stop: nothing runs until the period resets.
        case stopped
    }

    public let state: State
    public let monthlyCapUSD: Double
    public let spentUSD: Double
    public let periodStart: Date
    public let periodEnd: Date
    /// Why the state is what it is, one line.
    public let reason: String?
    /// What today's unattended work took from its own daily limits. Absent from older hosts.
    public let today: UnattendedToday?

    public init(
        state: State, monthlyCapUSD: Double, spentUSD: Double, periodStart: Date, periodEnd: Date, reason: String?,
        today: UnattendedToday? = nil
    ) {
        self.state = state
        self.monthlyCapUSD = monthlyCapUSD
        self.spentUSD = spentUSD
        self.periodStart = periodStart
        self.periodEnd = periodEnd
        self.reason = reason
        self.today = today
    }
}

/// The Supervisor's work today that nobody asked for, counted from the host's ledger (so it
/// survives a restart): scheduled runs (ideas and briefings) against their shared daily
/// ceiling, and wakes for followed goals against their daily count.
public struct UnattendedToday: Codable, Sendable, Hashable {
    /// Reserved and charged today by scheduled runs, margin included.
    public let scheduledUSD: Double
    public let scheduledCeilingUSD: Double
    public let wakes: Int
    public let maxWakes: Int

    public init(scheduledUSD: Double, scheduledCeilingUSD: Double, wakes: Int, maxWakes: Int) {
        self.scheduledUSD = scheduledUSD
        self.scheduledCeilingUSD = scheduledCeilingUSD
        self.wakes = wakes
        self.maxWakes = maxWakes
    }
}

/// Everything the project page shows from the supervisor, sent when a client opens it.
public struct ProjectSupervisorState: Codable, Sendable, Hashable {
    public let projectPath: String
    public let summary: ProjectSummary?
    /// Newest first; dismissed ideas are left out.
    public let ideas: [SupervisorIdea]
    /// Oldest first, the latest 200 messages.
    public let thread: [ThreadMessage]
    /// True while the supervisor is working on something for this project.
    public let busy: Bool
    /// The notes the user saved for this project, oldest first. Absent from older hosts.
    public let notes: [SupervisorNote]
    /// The project's suggestions feed (its ideas and problems), in feed order, at most
    /// `maxSuggestions`. Absent from older hosts.
    public let suggestions: [Suggestion]

    /// The most suggestions a state carries; more are left out.
    public static let maxSuggestions = 50

    public init(
        projectPath: String, summary: ProjectSummary?, ideas: [SupervisorIdea], thread: [ThreadMessage], busy: Bool,
        notes: [SupervisorNote] = [], suggestions: [Suggestion] = []
    ) {
        self.projectPath = projectPath
        self.summary = summary
        self.ideas = ideas
        self.thread = thread
        self.busy = busy
        self.notes = notes
        self.suggestions = Array(suggestions.prefix(Self.maxSuggestions))
    }

    private enum CodingKeys: String, CodingKey {
        case projectPath, summary, ideas, thread, busy, notes, suggestions
    }

    /// Tolerant of the notes and the suggestions: absent (an older host) or not a list, they
    /// read as none; one malformed element is left out and the rest are kept.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        projectPath = try container.decode(String.self, forKey: .projectPath)
        summary = try container.decodeIfPresent(ProjectSummary.self, forKey: .summary)
        ideas = try container.decode([SupervisorIdea].self, forKey: .ideas)
        thread = try container.decode([ThreadMessage].self, forKey: .thread)
        busy = try container.decode(Bool.self, forKey: .busy)
        notes = Self.decodeList(SupervisorNote.self, .notes, from: container)
        suggestions = Array(Self.decodeList(Suggestion.self, .suggestions, from: container).prefix(Self.maxSuggestions))
    }

    /// The list under `key`: none when it is absent or not a list; a malformed element is left
    /// out and the rest kept.
    private static func decodeList<Element: Decodable>(
        _ type: Element.Type, _ key: CodingKeys, from container: KeyedDecodingContainer<CodingKeys>
    ) -> [Element] {
        guard var list = try? container.nestedUnkeyedContainer(forKey: key) else { return [] }
        var elements: [Element] = []
        while !list.isAtEnd {
            if let element = try? list.decode(Element.self) {
                elements.append(element)
            } else {
                // Steps over the malformed one: any JSON value decodes as a `JSONValue`.
                _ = try? list.decode(JSONValue.self)
            }
        }
        return elements
    }
}

/// The bounds of a doctor's hook test that both sides show.
public enum HookTestLimits {
    /// Seconds a hook test may run before its process group is killed.
    public static let timeoutSeconds = 10
}

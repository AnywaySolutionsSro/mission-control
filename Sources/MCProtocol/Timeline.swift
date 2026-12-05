import Foundation

/// One entry of a session's conversation, read by the host from Claude Code's transcript
/// and drawn by the client's session view instead of the raw terminal.
///
/// Every string in here comes from the transcript, which the agent wrote: clients treat it
/// as untrusted text (sanitized before display, never interpreted as markup or commands).
public struct TimelineItem: Codable, Sendable, Hashable, Identifiable {
    /// Stable across updates: the transcript record's id, plus the content block index.
    /// A later item with the same id replaces the earlier one (a tool call that finished).
    public let id: String
    public let at: Date
    public let kind: Kind
    /// Who sent a `userMessage` when it was not the person at the keyboard: the Supervisor,
    /// under a standing grant the user gave (`HostFeature.messageAuthors`). Nil for anything
    /// the user sent, for every other kind, and from an older host. An older client ignores
    /// the field and draws the message as the user's, as it did before.
    public let author: MessageAuthor?

    public init(id: String, at: Date, kind: Kind, author: MessageAuthor? = nil) {
        self.id = id
        self.at = at
        self.kind = kind
        self.author = author
    }

    /// The same item, sent by `author`.
    public func authored(by author: MessageAuthor?) -> TimelineItem {
        TimelineItem(id: id, at: at, kind: kind, author: author)
    }

    private enum CodingKeys: String, CodingKey {
        case id, at, kind, author
    }

    /// An author that does not read (a newer host's) reads as `unknown`: never as the user's.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        at = try container.decode(Date.self, forKey: .at)
        kind = try container.decode(Kind.self, forKey: .kind)
        author = try container.decodeIfPresent(MessageAuthor.self, forKey: .author)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(at, forKey: .at)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(author, forKey: .author)
    }

    public enum Kind: Codable, Sendable, Hashable {
        /// Something the user typed or sent (prompt, reply).
        case userMessage(text: String)
        /// Claude's visible reply text (Markdown source; rendered as plain styled text).
        case assistantText(text: String)
        /// A tool Claude ran or is running.
        case toolCall(ToolCall)
        /// Claude's current plan (its latest todo list); the newest one is the plan.
        case plan([PlanStep])
        /// Something the host says about the conversation (interrupted, compacted, resumed,
        /// handed to a terminal): a thin row, not a message (protocol version 3).
        case notice(text: String)
        /// A record kind this client doesn't know; skipped when drawing.
        case unknown

        private enum Tag: String, Codable {
            case userMessage, assistantText, toolCall, plan, notice
        }

        private enum CodingKeys: String, CodingKey {
            case kind, text, toolCall, steps
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard let tag = try? container.decode(Tag.self, forKey: .kind) else {
                self = .unknown
                return
            }
            switch tag {
            case .userMessage: self = .userMessage(text: try container.decode(String.self, forKey: .text))
            case .assistantText: self = .assistantText(text: try container.decode(String.self, forKey: .text))
            case .toolCall: self = .toolCall(try container.decode(ToolCall.self, forKey: .toolCall))
            case .plan: self = .plan(try container.decode([PlanStep].self, forKey: .steps))
            case .notice: self = .notice(text: try container.decode(String.self, forKey: .text))
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .userMessage(let text):
                try container.encode(Tag.userMessage, forKey: .kind)
                try container.encode(text, forKey: .text)
            case .assistantText(let text):
                try container.encode(Tag.assistantText, forKey: .kind)
                try container.encode(text, forKey: .text)
            case .toolCall(let call):
                try container.encode(Tag.toolCall, forKey: .kind)
                try container.encode(call, forKey: .toolCall)
            case .plan(let steps):
                try container.encode(Tag.plan, forKey: .kind)
                try container.encode(steps, forKey: .steps)
            case .notice(let text):
                try container.encode(Tag.notice, forKey: .kind)
                try container.encode(text, forKey: .text)
            case .unknown:
                try container.encode("unknown", forKey: .kind)
            }
        }
    }
}

/// Who sent a user message that the user did not type (`TimelineItem.author`).
public enum MessageAuthor: String, LenientEnum {
    /// The Supervisor, under a standing grant the user gave.
    case supervisor
    /// An author this version does not know: drawn as not the user's.
    case unknown

    public static let fallback = MessageAuthor.unknown
}

public struct ToolCall: Codable, Sendable, Hashable {
    public enum Status: String, Codable, Sendable, Hashable {
        case running, succeeded, failed
    }

    /// Claude's tool_use id; the matching tool_result updates this call.
    public let toolUseId: String
    /// The tool's name as Claude Code reports it (`Bash`, `Read`, `Edit`, `mcp__…`).
    public let name: String
    /// One line for the capsule: the command, the file path, the pattern. Already bounded
    /// by the host (≤ 200 characters); still untrusted text.
    public let summary: String
    /// More of the input or result for an expanded view, bounded by the host (≤ 4 KiB).
    public let detail: String?
    public let status: Status
    /// When the result arrived, how long it took.
    public let durationMs: Int?
    /// For file tools: the file, and for edits the lines added and removed.
    public let filePath: String?
    public let linesAdded: Int?
    public let linesRemoved: Int?
    /// An `AskUserQuestion` call: what Claude asked, and the answers once its result came
    /// (none when the user skipped). `nil` for every other tool and from an older host.
    public let question: QuestionPrompt?
    /// The tool call this one ran under (a subagent's work nests under its Task call).
    /// `nil` at the top level, and from a host that predates it.
    public let parentToolUseId: String?
    /// The user changed the tool's input before it ran. `nil` when the agent does not say.
    public let userModified: Bool?
    /// For a command: the host checked that `summary` is the whole command, byte for byte (it
    /// had no newline, was not cut and holds no `$'…'` quoting). `nil` when it did not, for
    /// every other tool, and from an older host: then `summary` may be only part of it.
    public let summaryIsWhole: Bool?
    /// A subagent call: the tokens its subagent used, as last reported (`TokenCount`). `nil`
    /// for every other tool, when the agent did not say, and from an older host.
    public let tokens: Int?

    public init(
        toolUseId: String,
        name: String,
        summary: String,
        detail: String? = nil,
        status: Status,
        durationMs: Int? = nil,
        filePath: String? = nil,
        linesAdded: Int? = nil,
        linesRemoved: Int? = nil,
        question: QuestionPrompt? = nil,
        parentToolUseId: String? = nil,
        userModified: Bool? = nil,
        summaryIsWhole: Bool? = nil,
        tokens: Int? = nil
    ) {
        self.toolUseId = toolUseId
        self.name = name
        self.summary = summary
        self.detail = detail
        self.status = status
        self.durationMs = durationMs
        self.filePath = filePath
        self.linesAdded = linesAdded
        self.linesRemoved = linesRemoved
        self.question = question
        self.parentToolUseId = parentToolUseId
        self.userModified = userModified
        self.summaryIsWhole = summaryIsWhole
        self.tokens = TokenCount.valid(tokens)
    }

    private enum CodingKeys: String, CodingKey {
        case toolUseId, name, summary, detail, status, durationMs, filePath, linesAdded, linesRemoved, question
        case parentToolUseId, userModified, summaryIsWhole, tokens
    }

    /// The fields an older host also sent decode as before; a `question` that does not
    /// decode reads as none, and so do `parentToolUseId`, `userModified` and `tokens` (also
    /// when out of bounds).
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        toolUseId = try container.decode(String.self, forKey: .toolUseId)
        name = try container.decode(String.self, forKey: .name)
        summary = try container.decode(String.self, forKey: .summary)
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
        status = try container.decode(Status.self, forKey: .status)
        durationMs = try container.decodeIfPresent(Int.self, forKey: .durationMs)
        filePath = try container.decodeIfPresent(String.self, forKey: .filePath)
        linesAdded = try container.decodeIfPresent(Int.self, forKey: .linesAdded)
        linesRemoved = try container.decodeIfPresent(Int.self, forKey: .linesRemoved)
        question = (try? container.decodeIfPresent(QuestionPrompt.self, forKey: .question)) ?? nil
        parentToolUseId = (try? container.decodeIfPresent(String.self, forKey: .parentToolUseId)) ?? nil
        userModified = (try? container.decodeIfPresent(Bool.self, forKey: .userModified)) ?? nil
        summaryIsWhole = (try? container.decodeIfPresent(Bool.self, forKey: .summaryIsWhole)) ?? nil
        tokens = TokenCount.valid((try? container.decodeIfPresent(Int.self, forKey: .tokens)) ?? nil)
    }
}

public struct PlanStep: Codable, Sendable, Hashable {
    public enum State: String, Codable, Sendable, Hashable {
        case pending, active, done
    }

    public let title: String
    public let state: State

    public init(title: String, state: State) {
        self.title = title
        self.state = state
    }
}

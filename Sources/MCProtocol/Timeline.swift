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

    public init(id: String, at: Date, kind: Kind) {
        self.id = id
        self.at = at
        self.kind = kind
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
        /// A record kind this client doesn't know; skipped when drawing.
        case unknown

        private enum Tag: String, Codable {
            case userMessage, assistantText, toolCall, plan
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
            case .unknown:
                try container.encode("unknown", forKey: .kind)
            }
        }
    }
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

    public init(
        toolUseId: String,
        name: String,
        summary: String,
        detail: String? = nil,
        status: Status,
        durationMs: Int? = nil,
        filePath: String? = nil,
        linesAdded: Int? = nil,
        linesRemoved: Int? = nil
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

import Foundation

/// Work a Claude session started in the background (`run_in_background`) and has not heard
/// the end of: a shell (`gh run watch …`) or an agent. While one runs, an idle session is
/// not finished: Claude continues by itself when it ends.
///
/// The host learns of them from the session's transcript; `summary` is the agent's text
/// (the command or the agent's description), shown sanitized.
public struct BackgroundTaskInfo: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case shell, agent
        /// A kind from a newer host; shown neutrally.
        case unknown

        public init(from decoder: any Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    /// A session reports at most this many; a host that knows of more reports none
    /// (it cannot tell which are still running).
    public static let maxTasks = 64

    /// `toolUseId` longer than this reads as unknown.
    public static let maxToolUseIdBytes = 128

    /// Claude Code's task id (`bixb61na7`, an agent id).
    public let id: String
    public let kind: Kind
    public let summary: String
    /// When the host first heard of it, on the host's clock. Nil from an older host.
    public let startedAt: Date?
    /// The tool call that launched it (Claude's `tool_use_id`), 1–128 bytes. Nil when the
    /// agent did not say, and from an older host.
    public let toolUseId: String?
    /// The tokens it has used so far, as the agent last reported. Nil when it reported none.
    public let tokens: Int?

    public init(
        id: String, kind: Kind, summary: String, startedAt: Date? = nil, toolUseId: String? = nil, tokens: Int? = nil
    ) {
        self.id = id
        self.kind = kind
        self.summary = summary
        self.startedAt = startedAt
        self.toolUseId = toolUseId.flatMap { (1...Self.maxToolUseIdBytes).contains($0.utf8.count) ? $0 : nil }
        self.tokens = TokenCount.valid(tokens)
    }

    /// The same task with its tokens as now reported.
    public func with(tokens: Int?) -> BackgroundTaskInfo {
        BackgroundTaskInfo(id: id, kind: kind, summary: summary, startedAt: startedAt, toolUseId: toolUseId, tokens: tokens)
    }

    /// The same task with `startedAt` as its start.
    public func with(startedAt: Date?) -> BackgroundTaskInfo {
        BackgroundTaskInfo(id: id, kind: kind, summary: summary, startedAt: startedAt, toolUseId: toolUseId, tokens: tokens)
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, summary, startedAt, toolUseId, tokens
    }

    /// An unknown kind reads as `.unknown`, a missing summary as empty; the id is required.
    /// A start, call or token count that is missing, malformed or out of bounds reads as nil.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(String.self, forKey: .id),
            kind: (try? container.decodeIfPresent(Kind.self, forKey: .kind)) ?? .unknown,
            summary: (try? container.decodeIfPresent(String.self, forKey: .summary)) ?? "",
            startedAt: (try? container.decodeIfPresent(Date.self, forKey: .startedAt)) ?? nil,
            toolUseId: (try? container.decodeIfPresent(String.self, forKey: .toolUseId)) ?? nil,
            tokens: (try? container.decodeIfPresent(Int.self, forKey: .tokens)) ?? nil)
    }
}

/// A count of tokens an agent reported: 0 to `max`. Anything else (negative, fractional,
/// not finite, absurdly large) is no count.
public enum TokenCount {
    /// 2^50: far beyond any real count, and exact as a JSON number.
    public static let max = 1 << 50

    public static func valid(_ value: Int?) -> Int? {
        value.flatMap { (0...max).contains($0) ? $0 : nil }
    }

    /// A JSON number as a count: a whole number from 0 to `max`.
    public static func valid(number value: Double) -> Int? {
        guard value.isFinite, value >= 0, value <= Double(max), value.rounded() == value else { return nil }
        return Int(value)
    }
}

extension SessionInfo {
    /// The session's background work as a peer sent it: anything malformed reads as none,
    /// and at most `BackgroundTaskInfo.maxTasks` are kept.
    static func decodeBackgroundTasks<Key: CodingKey>(
        from container: KeyedDecodingContainer<Key>, forKey key: Key
    ) -> [BackgroundTaskInfo]? {
        let tasks = (try? container.decodeIfPresent([BackgroundTaskInfo].self, forKey: key)) ?? nil
        return tasks.map { Array($0.prefix(BackgroundTaskInfo.maxTasks)) }
    }
}

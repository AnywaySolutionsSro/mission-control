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

    /// Claude Code's task id (`bixb61na7`, an agent id).
    public let id: String
    public let kind: Kind
    public let summary: String

    public init(id: String, kind: Kind, summary: String) {
        self.id = id
        self.kind = kind
        self.summary = summary
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, summary
    }

    /// An unknown kind reads as `.unknown`, a missing summary as empty; the id is required.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        kind = (try? container.decodeIfPresent(Kind.self, forKey: .kind)) ?? .unknown
        summary = (try? container.decodeIfPresent(String.self, forKey: .summary)) ?? ""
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

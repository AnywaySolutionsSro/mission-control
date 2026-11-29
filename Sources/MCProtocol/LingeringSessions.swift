import Foundation

/// An agent that still runs on the Studio and that Octopod does not drive: an agent's TUI in
/// a terminal session of the app's tmux server, started by a build from before structured
/// sessions, or a durable agent whose broker runs but whom Octopod cannot take over. The
/// host lists them (`ServerMessage.lingeringSessions`) and ends one only when the user
/// clicks End (`ClientMessage.endLingeringSessions`). A client only shows them.
public struct LingeringSession: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable, Hashable, CaseIterable {
        /// A terminal session from before the update: an agent's TUI in tmux.
        case terminal
        /// A session's agent that runs under its broker and cannot be taken over: Codex
        /// loaded its thread writable in a folder that Codex no longer trusts.
        case agent
        /// A kind from a newer host: shown, never ended.
        case unknown

        public init(from decoder: any Decoder) throws {
            self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public static let maxIdBytes = 160
    public static let maxNameLength = 64
    public static let maxPathLength = 1024
    /// At most this many are listed, and ended in one request.
    public static let maxCount = 64

    /// `terminal:<tmux session name>` or `agent:<session id>`: what `endLingeringSessions`
    /// names. The host looks it up again in its own list.
    public let id: String
    public let kind: Kind
    public let agent: AgentKind
    /// The tmux session's name, or the Octopod session's.
    public let name: String
    /// The conversation it runs, when the host could read it; a UUID.
    public let conversationId: String?
    /// The folder it runs in, when known.
    public let cwd: String?

    public init(id: String, kind: Kind, agent: AgentKind, name: String, conversationId: String?, cwd: String?) {
        self.id = String(decoding: Array(id.utf8.prefix(Self.maxIdBytes)), as: UTF8.self)
        self.kind = kind
        self.agent = agent
        let plain = TextSanitizer.plain(name, maxLength: Self.maxNameLength)
        self.name = plain.isEmpty ? "session" : plain
        self.conversationId = conversationId.flatMap(UUID.init(uuidString:)).map { $0.uuidString.lowercased() }
        self.cwd = cwd.map { TextSanitizer.plain($0, maxLength: Self.maxPathLength) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, agent, name, conversationId, cwd
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(String.self, forKey: .id)
        guard !id.isEmpty, id.utf8.count <= Self.maxIdBytes else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: container, debugDescription: "invalid id")
        }
        self.init(
            id: id, kind: try container.decode(Kind.self, forKey: .kind), agent: try container.decode(AgentKind.self, forKey: .agent),
            name: try container.decode(String.self, forKey: .name),
            conversationId: try container.decodeIfPresent(String.self, forKey: .conversationId),
            cwd: try container.decodeIfPresent(String.self, forKey: .cwd))
    }

    /// At most `maxCount` of `list`, in order.
    public static func bounded(_ list: [LingeringSession]) -> [LingeringSession] {
        Array(list.prefix(maxCount))
    }
}

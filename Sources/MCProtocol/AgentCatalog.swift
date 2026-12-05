import Foundation

/// One command a session offers in the palette: Octopod's own, the agent's built-ins, the
/// user's custom commands and skills. The host builds the list from the agent's catalog, so
/// every string is the agent's text: bounded and cleaned by the host, drawn as untrusted.
public struct AgentCommandInfo: Codable, Sendable, Hashable, Identifiable {
    public enum Source: String, Codable, Sendable {
        case octopod, builtin, custom, skill
        /// A source from a newer host; shown neutrally.
        case unknown

        public init(from decoder: any Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public enum Surface: String, Codable, Sendable {
        case model, effort, mode, resume, rename, help, plan, endSession
        /// The Review sheet, the composer's `@` picker, and the session's background work.
        case review, mention, background
        /// A surface from a newer host; the client has nothing to open for it.
        case unknown

        public init(from decoder: any Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    /// native: a `SessionCommand` the host runs. ui: a surface the client already has. passthrough: sent as typed.
    /// terminal: only the agent's own TUI can do it ("Open in terminal"), and `reason` says why.
    public enum Route: Codable, Sendable, Hashable {
        case native(SessionCommand.Name), ui(Surface), passthrough, terminal(reason: String)
    }

    /// Without the leading slash.
    public let name: String
    public let summary: String
    public let argumentHint: String?
    public let aliases: [String]
    public let source: Source
    public let route: Route
    /// Running it writes the user's or the project's agent configuration: the client says so.
    public let changesUserConfig: Bool

    public var id: String { name }

    public init(
        name: String, summary: String, argumentHint: String?, aliases: [String], source: Source, route: Route,
        changesUserConfig: Bool
    ) {
        self.name = name
        self.summary = summary
        self.argumentHint = argumentHint
        self.aliases = aliases
        self.source = source
        self.route = route
        self.changesUserConfig = changesUserConfig
    }
}

/// One MCP server of a session and whether it is usable.
public struct McpServerInfo: Codable, Sendable, Hashable, Identifiable {
    public enum State: String, Codable, Sendable {
        case connected, pending, failed, needsAuth, disabled
        /// A state from a newer host; shown neutrally.
        case unknown

        public init(from decoder: any Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public let name: String
    public let state: State
    public let toolCount: Int?

    public var id: String { name }

    public init(name: String, state: State, toolCount: Int?) {
        self.name = name
        self.state = state
        self.toolCount = toolCount
    }
}

/// What a session offers right now: its commands, agents, apps, models, modes and MCP
/// servers (`ServerMessage.sessionCatalog`, sent again whenever it changes).
public struct SessionCatalog: Codable, Sendable, Hashable {
    public let sessionId: String
    public let commands: [AgentCommandInfo]
    public let agents: [String]
    public let models: [AgentModelOption]
    /// The modes the session can switch to, in the order Shift-Tab cycles them.
    public let modes: [PermissionMode]
    public let mcp: [McpServerInfo]
    /// Codex's apps and connectors, by name, for the `@` picker. Empty for Claude, and from
    /// a host that predates them.
    public let apps: [String]

    public init(
        sessionId: String, commands: [AgentCommandInfo], agents: [String], models: [AgentModelOption],
        modes: [PermissionMode], mcp: [McpServerInfo], apps: [String] = []
    ) {
        self.sessionId = sessionId
        self.commands = commands
        self.agents = agents
        self.models = models
        self.modes = modes
        self.mcp = mcp
        self.apps = apps
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId, commands, agents, models, modes, mcp, apps
    }

    /// Lenient, so a newer host's catalog still arrives and never ends the connection:
    /// - a missing list is empty;
    /// - a command, model or MCP server that does not decode is left out, and so is a command
    ///   whose route is a native command this version does not know;
    /// - a mode is kept once: a mode this version does not know reads as `.rules`
    ///   (`PermissionMode`), and the repeat that makes is dropped.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try container.decode(String.self, forKey: .sessionId)
        commands = (try container.decodeIfPresent([Readable<AgentCommandInfo>].self, forKey: .commands) ?? [])
            .compactMap(\.value)
            .filter { $0.route != .native(.unknown) }
        agents = try container.decodeIfPresent([String].self, forKey: .agents) ?? []
        models = (try container.decodeIfPresent([Readable<AgentModelOption>].self, forKey: .models) ?? [])
            .compactMap(\.value)
        var seen: Set<PermissionMode> = []
        modes = (try container.decodeIfPresent([PermissionMode].self, forKey: .modes) ?? [])
            .filter { seen.insert($0).inserted }
        mcp = (try container.decodeIfPresent([Readable<McpServerInfo>].self, forKey: .mcp) ?? []).compactMap(\.value)
        apps = (try? container.decodeIfPresent([String].self, forKey: .apps)) ?? []
    }

    /// An array element that may not decode: `nil` instead of failing the whole array.
    private struct Readable<Value: Decodable>: Decodable {
        let value: Value?

        init(from decoder: any Decoder) throws {
            value = try? Value(from: decoder)
        }
    }
}

/// Something the user named in a message with `@`: a file or image of the project, an agent,
/// a skill or an app. The host validates it; the path, if any, is relative to the session's folder.
public struct Mention: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case file, image, agent, skill, app
        /// A kind from a newer client. The host drops the mention and keeps the message.
        case unknown

        public init(from decoder: any Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public let kind: Kind
    public let name: String
    public let path: String?

    public init(kind: Kind, name: String, path: String?) {
        self.kind = kind
        self.name = name
        self.path = path
    }
}

extension Array where Element == Mention {
    /// Without the mentions of a kind this version does not know.
    public var known: [Mention] {
        filter { $0.kind != .unknown }
    }
}

/// One result of the agent's own file search (`ServerMessage.fileMatches`), relative to the
/// session's folder.
public struct FileMatch: Codable, Sendable, Hashable {
    public let path: String
    public let isDirectory: Bool

    public init(path: String, isDirectory: Bool) {
        self.path = path
        self.isDirectory = isDirectory
    }
}

/// What became of a message sent while the agent worked: waiting for the agent, taken into
/// its turn, or dropped (an interrupt). A state this version does not know reads as `.queued`.
public enum InputState: String, Codable, Sendable {
    case queued, delivered, dropped

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .queued
    }
}

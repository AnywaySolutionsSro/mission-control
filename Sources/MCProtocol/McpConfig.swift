import Foundation

/// Where an agent keeps an MCP server's configuration (`claude mcp add -s …`). Codex has one
/// place only, its user configuration, shown as `user`.
public enum McpScope: String, Codable, Sendable, CaseIterable {
    /// This project, for this user only (Claude's default).
    case local
    /// The project's `.mcp.json`, shared with everyone who checks the project out.
    case project
    /// Every project of this user.
    case user
    /// A place the user cannot change from Octopod (managed, a plug-in, claude.ai), or one
    /// from a newer host. Never written.
    case unknown

    public static let allCases: [McpScope] = [.local, .project, .user]

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// How the agent reaches the server.
public enum McpTransport: String, Codable, Sendable, CaseIterable {
    /// A program the agent starts, talking over stdin and stdout.
    case stdio
    /// A streamable HTTP endpoint.
    case http
    /// A server-sent-events endpoint (Claude only).
    case sse
    /// A transport from a newer host, or one this version does not offer (WebSocket).
    case unknown

    public static let allCases: [McpTransport] = [.stdio, .http, .sse]

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// One environment variable or HTTP header of a server. `value` nil keeps the value the
/// server has now (an edit that does not change it): the host reads it from the agent's CLI
/// when the change runs. A value is a secret: it is never shown, logged or sent back.
public struct McpSetting: Codable, Sendable, Hashable {
    public let name: String
    public let value: String?

    public init(name: String, value: String?) {
        self.name = name
        self.value = value
    }
}

/// A server as the user wants it to be: what Add and Edit send.
public struct McpServerSpec: Codable, Sendable, Hashable {
    public let name: String
    public let scope: McpScope
    public let transport: McpTransport
    /// The program of a `stdio` server, and its arguments, one per element. Never a shell line.
    public let command: String?
    public let args: [String]
    public let env: [McpSetting]
    /// The endpoint of an `http` or `sse` server.
    public let url: String?
    public let headers: [McpSetting]
    /// Codex only, `http`: the name of the environment variable Codex reads its bearer token
    /// from. A name, never the token.
    public let bearerTokenEnvVar: String?

    public init(
        name: String, scope: McpScope, transport: McpTransport, command: String? = nil, args: [String] = [], env: [McpSetting] = [],
        url: String? = nil, headers: [McpSetting] = [], bearerTokenEnvVar: String? = nil
    ) {
        self.name = name
        self.scope = scope
        self.transport = transport
        self.command = command
        self.args = args
        self.env = env
        self.url = url
        self.headers = headers
        self.bearerTokenEnvVar = bearerTokenEnvVar
    }
}

/// What the user asks the agent's CLI to change.
public enum McpChange: Codable, Sendable, Hashable {
    case add(McpServerSpec)
    /// Edit: server `name` in `scope` becomes `spec` (a new name or scope included).
    case replace(name: String, scope: McpScope, with: McpServerSpec)
    case remove(name: String, scope: McpScope)

    /// The server the change is about, as the user named it.
    public var serverName: String {
        switch self {
        case .add(let spec): spec.name
        case .replace(let name, _, _), .remove(let name, _): name
        }
    }

    /// The same change with every secret value taken out (names kept).
    public var masked: McpChange {
        switch self {
        case .add(let spec): .add(spec.masked)
        case .replace(let name, let scope, let spec): .replace(name: name, scope: scope, with: spec.masked)
        case .remove: self
        }
    }
}

extension McpServerSpec {
    /// The same server with every environment and header value taken out (names kept).
    public var masked: McpServerSpec {
        McpServerSpec(
            name: name, scope: scope, transport: transport, command: command, args: args,
            env: env.map { McpSetting(name: $0.name, value: nil) }, url: url, headers: headers.map { McpSetting(name: $0.name, value: nil) },
            bearerTokenEnvVar: bearerTokenEnvVar)
    }
}

/// One configured server as the host read it from the agent's CLI. Values of environment
/// variables and headers are never read into it: only their names.
public struct McpServerEntry: Codable, Sendable, Hashable, Identifiable {
    public let name: String
    public let scope: McpScope
    public let transport: McpTransport
    public let command: String?
    public let args: [String]
    public let url: String?
    public let envNames: [String]
    public let headerNames: [String]
    public let state: McpServerInfo.State
    /// What the CLI said went wrong, cleaned and cut; nil when it said nothing.
    public let issue: String?
    public let toolCount: Int?
    /// A live session of this agent that lists the server: where Sign in runs
    /// (`SessionCommand.mcpLogin`). Nil when no session can sign in to it now.
    public let signInSession: String?
    /// The arguments were read back from the CLI's text (`claude mcp get` joins them with
    /// spaces): one that held a space or a quote reads as several. An edit must have them
    /// checked by the user.
    public let argsFromText: Bool
    /// The program, an argument or the address was cut or cleaned for display: Octopod
    /// cannot write the server back as it is, so it does not edit it.
    public let isCut: Bool
    /// Codex's bearer-token variable name, when it has one.
    public let bearerTokenEnvVar: String?

    public var id: String { scope.rawValue + "/" + name }

    /// Octopod can remove it: it is in a place the CLI writes.
    public var isEditable: Bool { scope != .unknown }

    /// Octopod can edit it: it can be removed, and nothing of it was cut.
    public var canEdit: Bool { isEditable && !isCut }

    public init(
        name: String, scope: McpScope, transport: McpTransport, command: String? = nil, args: [String] = [], url: String? = nil,
        envNames: [String] = [], headerNames: [String] = [], state: McpServerInfo.State, issue: String? = nil,
        toolCount: Int? = nil, signInSession: String? = nil, argsFromText: Bool = false, isCut: Bool = false,
        bearerTokenEnvVar: String? = nil
    ) {
        self.name = name
        self.scope = scope
        self.transport = transport
        self.command = command
        self.args = args
        self.url = url
        self.envNames = envNames
        self.headerNames = headerNames
        self.state = state
        self.issue = issue
        self.toolCount = toolCount
        self.signInSession = signInSession
        self.argsFromText = argsFromText
        self.isCut = isCut
        self.bearerTokenEnvVar = bearerTokenEnvVar
    }

    /// The same server, with a live session's state and tools and where it can sign in.
    public func with(state: McpServerInfo.State, toolCount: Int?, signInSession: String?) -> McpServerEntry {
        McpServerEntry(
            name: name, scope: scope, transport: transport, command: command, args: args, url: url, envNames: envNames,
            headerNames: headerNames, state: state, issue: issue, toolCount: toolCount, signInSession: signInSession,
            argsFromText: argsFromText, isCut: isCut, bearerTokenEnvVar: bearerTokenEnvVar)
    }
}

/// The servers of one agent for one project (`projectPath`), or the user's own when
/// `projectPath` is nil (`ServerMessage.mcpServers`).
public struct McpServerList: Codable, Sendable, Hashable {
    public let agent: AgentKind
    public let projectPath: String?
    public let servers: [McpServerEntry]
    /// Why the list could not be read, in the host's words; nil when it was.
    public let failure: String?

    public init(agent: AgentKind, projectPath: String?, servers: [McpServerEntry], failure: String? = nil) {
        self.agent = agent
        self.projectPath = projectPath
        self.servers = servers
        self.failure = failure
    }
}

/// Exactly what a confirmation will run, and the single-use token that confirms it
/// (`ServerMessage.mcpChangePreview`).
public struct McpChangePreview: Codable, Sendable, Hashable, Identifiable {
    public let token: UUID
    public let agent: AgentKind
    public let projectPath: String?
    public let change: McpChange
    /// The folder the commands run in.
    public let directory: String
    /// Each command in order, one argument per element, every secret value masked.
    public let commands: [[String]]
    /// What the first command that reads its standard input is given, secrets masked; nil
    /// when none reads it.
    public let input: String?
    public let expiresAt: Date

    public var id: UUID { token }

    public init(
        token: UUID, agent: AgentKind, projectPath: String?, change: McpChange, directory: String, commands: [[String]],
        input: String?, expiresAt: Date
    ) {
        self.token = token
        self.agent = agent
        self.projectPath = projectPath
        // A preview never carries the user's secret values back: only their names.
        self.change = change.masked
        self.directory = directory
        self.commands = commands
        self.input = input
        self.expiresAt = expiresAt
    }

    private enum CodingKeys: String, CodingKey {
        case token, agent, projectPath, change, directory, commands, input, expiresAt
    }

    /// Decoded through `init`, so a preview read from the wire is masked too.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            token: try container.decode(UUID.self, forKey: .token), agent: try container.decode(AgentKind.self, forKey: .agent),
            projectPath: try container.decodeIfPresent(String.self, forKey: .projectPath),
            change: try container.decode(McpChange.self, forKey: .change), directory: try container.decode(String.self, forKey: .directory),
            commands: try container.decode([[String]].self, forKey: .commands),
            input: try container.decodeIfPresent(String.self, forKey: .input), expiresAt: try container.decode(Date.self, forKey: .expiresAt))
    }

    /// The commands as the user reads them: one line each, arguments with a space or a
    /// quote in single quotes.
    public var displayLines: [String] {
        commands.map { $0.map(McpCommandText.shown).joined(separator: " ") }
    }
}

/// What the commands of a confirmed change came to (`ServerMessage.mcpChangeResult`).
public struct McpChangeResult: Codable, Sendable, Hashable {
    public let agent: AgentKind
    public let projectPath: String?
    public let serverName: String
    public let succeeded: Bool
    /// The host's words, or the CLI's (cleaned and cut).
    public let message: String

    public init(agent: AgentKind, projectPath: String?, serverName: String, succeeded: Bool, message: String) {
        self.agent = agent
        self.projectPath = projectPath
        self.serverName = serverName
        self.succeeded = succeeded
        self.message = message
    }
}

/// How an argument is shown in a command line. Display only: nothing runs through a shell.
public enum McpCommandText {
    static let plain = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:=@,+%".unicodeScalars)

    /// `argument` as it is when it holds only plain characters, else in single quotes.
    public static func shown(_ argument: String) -> String {
        guard argument.isEmpty || !argument.unicodeScalars.allSatisfy(plain.contains) else { return argument }
        return ShellQuote.quote(argument)
    }

    /// What a secret value is shown as.
    public static let mask = "•••"
}

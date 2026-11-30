import Foundation
import MCProtocol

/// One environment variable or header row of the form. `keeps` is an edit's row whose value
/// the user did not touch: the host keeps the server's current value (never shown here).
public struct McpDraftSetting: Equatable, Sendable, Identifiable {
    public let id: UUID
    public var name: String
    public var value: String
    public var keeps: Bool

    public init(id: UUID = UUID(), name: String = "", value: String = "", keeps: Bool = false) {
        self.id = id
        self.name = name
        self.value = value
        self.keeps = keeps
    }

    /// A row with neither a name nor a value is left out.
    var isBlank: Bool { name.isEmpty && value.isEmpty && !keeps }

    var setting: McpSetting {
        McpSetting(name: name, value: keeps && value.isEmpty ? nil : value)
    }
}

/// The add or edit form of a server, as the user fills it in. Its change is checked with the
/// same rules the host applies (`McpValidation`), so the form names the problem before
/// anything is sent.
public struct McpServerDraft: Equatable, Sendable {
    /// The server an edit replaces.
    public struct Original: Equatable, Sendable {
        public let name: String
        public let scope: McpScope
    }

    public let agent: AgentKind
    public let original: Original?
    public var name: String
    public var scope: McpScope
    public var transport: McpTransport
    public var command: String
    /// One argument per line.
    public var args: String
    public var url: String
    public var env: [McpDraftSetting]
    public var headers: [McpDraftSetting]
    /// Codex, address servers: the variable its bearer token is read from (a name only).
    public var bearerTokenEnvVar: String
    /// The sheet names a project: the project's scopes may be chosen. Without one, only the
    /// user's own.
    public let projectScoped: Bool
    /// The arguments as the CLI printed them back (`McpServerEntry.argsFromText`), while the
    /// user has neither confirmed nor changed them; nil when there is nothing to check.
    public private(set) var argsToCheck: String?

    /// A new server: in the project for this user (`local`) from a project, else the user's.
    public init(agent: AgentKind, projectScoped: Bool) {
        self.agent = agent
        self.projectScoped = projectScoped
        argsToCheck = nil
        bearerTokenEnvVar = ""
        original = nil
        name = ""
        scope = agent == .claude && projectScoped ? .local : .user
        transport = .stdio
        command = ""
        args = ""
        url = ""
        env = []
        headers = []
    }

    /// An edit of `server`: its settings, and its variables and headers by name, keeping
    /// their values unless the user types new ones.
    public init(agent: AgentKind, editing server: McpServerEntry, projectScoped: Bool = true) {
        self.agent = agent
        self.projectScoped = projectScoped
        bearerTokenEnvVar = server.bearerTokenEnvVar ?? ""
        original = Original(name: server.name, scope: server.scope)
        name = server.name
        scope = server.scope
        transport = server.transport
        command = server.command ?? ""
        args = server.args.joined(separator: "\n")
        url = server.url ?? ""
        env = server.envNames.map { McpDraftSetting(name: $0, keeps: true) }
        headers = server.headerNames.map { McpDraftSetting(name: $0, keeps: true) }
        argsToCheck = server.argsFromText && server.transport == .stdio && !server.args.isEmpty ? args : nil
    }

    public var isEdit: Bool { original != nil }
    public var scopes: [McpScope] { projectScoped ? McpValidation.scopes(for: agent) : [.user] }

    /// The arguments still need the user's look: read back from text and not changed since.
    public var argsNeedCheck: Bool { argsToCheck != nil && argsToCheck == args && transport == .stdio }

    /// "They are right": the user checked the arguments as shown.
    public mutating func confirmArgs() {
        argsToCheck = nil
    }

    static let argsCheckProblem = "Check the arguments: they were read back from text, so spaces and quotes may be wrong. Change them, or confirm them."
    public var transports: [McpTransport] { McpValidation.transports(for: agent) }
    /// Codex takes no headers from Octopod.
    public var offersHeaders: Bool { agent == .claude }

    /// The server as the form describes it now.
    public var spec: McpServerSpec {
        let isProgram = transport == .stdio
        let lines = args.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let arguments = Array(lines.reversed().drop { $0.isEmpty }.reversed())
        return McpServerSpec(
            name: name.trimmingCharacters(in: .whitespaces), scope: scope, transport: transport,
            command: isProgram ? command.trimmingCharacters(in: .whitespaces) : nil, args: isProgram ? arguments : [],
            env: isProgram ? env.filter { !$0.isBlank }.map(\.setting) : [], url: isProgram ? nil : url.trimmingCharacters(in: .whitespaces),
            headers: isProgram ? [] : headers.filter { !$0.isBlank }.map(\.setting),
            bearerTokenEnvVar: offersBearerToken && !bearer.isEmpty ? bearer : nil)
    }

    private var bearer: String { bearerTokenEnvVar.trimmingCharacters(in: .whitespaces) }

    /// Codex's address servers read a bearer token from a variable of the user's.
    public var offersBearerToken: Bool { agent == .codex && transport == .http }

    /// What is wrong with the form, in the user's words; nil when it can be saved.
    public var problem: String? {
        if argsNeedCheck { return Self.argsCheckProblem }
        return McpValidation.problem(with: spec, agent: agent, keeping: isEdit, userOnly: !projectScoped)
    }

    /// The change Save asks for; nil while the form has a problem.
    public var change: McpChange? {
        guard problem == nil else { return nil }
        guard let original else { return .add(spec) }
        return .replace(name: original.name, scope: original.scope, with: spec)
    }
}

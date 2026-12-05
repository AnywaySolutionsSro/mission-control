import Darwin
import Foundation
import MCProtocol

public enum HostConfigError: Error, Equatable, Sendable {
    /// No candidate location holds this executable.
    case executableNotFound(String)
    /// A configured path is not absolute (project roots may also start with `~/`).
    case notAbsolute(String)
    /// The config file is missing, not a regular file owned by this user, too large or malformed.
    case invalidFile(String)
    /// The config file could not be written.
    case writeFailed(String)
    /// The supervisor's spend limits are unusable (the reason, for Settings).
    case invalidSupervisor(String)
    /// A default agent, model or effort is not one the host can use.
    case invalidDefault(String)
    /// Too many project sources, or details for a source that is not listed.
    case invalidSource(String)
    /// The file would be larger than `load` accepts (`maxFileBytes`).
    case tooLarge(String)
    /// The MCP servers turned off in Octopod for this agent are unusable.
    case invalidMcpOff(String)
}

/// The host's settings, stored as JSON with mode 0600.
public struct HostConfig: Codable, Sendable, Equatable {
    public static let defaultProjectRoots = ["~/code"]
    static let maxFileBytes = 65_536
    static let claudeCandidates = ["~/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
    static let tmuxCandidates = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
    static let codexCandidates = ["~/.local/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]

    /// Directories whose git children are the startable projects. `~` means the home directory.
    public var projectRoots: [String]
    /// The kind and depth of the roots that are not a folder of repositories one level deep
    /// (`HostConfig+Sources`). Absent when there are none, so the file stays readable by an
    /// app that predates project sources.
    public var projectSourceDetails: [ProjectSource]?
    /// True once the projects are the explicit `.project` sources (P1); nil in a file
    /// written before, whose projects the host migrates once (`HostEngine+ProjectMigration`).
    public var explicitProjects: Bool?
    public var ntfy: NtfyConfig
    /// Absolute path of the `claude` executable, resolved at first run.
    public var claudePath: String
    /// Absolute path of the `tmux` executable, resolved at first run.
    public var tmuxPath: String
    /// Absolute path of the `codex` executable, or `nil` when none was found. Codex is
    /// optional: a config written before this field decodes it as `nil`, and
    /// `loadOrCreate` fills it in once a `codex` executable exists.
    public var codexPath: String?
    /// The supervisor's switch and monthly spend limits.
    public var supervisor: SupervisorConfig
    /// The agent New Session preselects; `nil` (and configs that predate it) is Claude.
    public var defaultAgent: AgentKind?
    /// Model and effort for new sessions per agent; `nil` leaves the agent's own defaults.
    public var claudeDefaults: AgentDefaults?
    public var codexDefaults: AgentDefaults?
    /// "Approve from phone"; nil until the user first turns it on.
    public var phone: PhoneApprovalsConfig?
    /// Housekeeping's automatic clean-up; nil (off) until the user turns it on.
    public var housekeeping: HousekeepingConfig?
    /// The MCP servers the owner turned off in Octopod, by agent (`AgentKind.rawValue`), each
    /// list sorted (`HostEngine+McpOff`). Nil until a server is first turned off. Octopod's
    /// own setting: the agents' files never change.
    public var mcpOff: [String: [String]]?

    public init(
        projectRoots: [String], ntfy: NtfyConfig, claudePath: String, tmuxPath: String, codexPath: String? = nil,
        supervisor: SupervisorConfig = .standard,
        defaultAgent: AgentKind? = nil, claudeDefaults: AgentDefaults? = nil, codexDefaults: AgentDefaults? = nil,
        phone: PhoneApprovalsConfig? = nil, explicitProjects: Bool? = true
    ) {
        self.projectRoots = projectRoots
        self.explicitProjects = explicitProjects
        self.ntfy = ntfy
        self.claudePath = claudePath
        self.tmuxPath = tmuxPath
        self.codexPath = codexPath
        self.supervisor = supervisor
        self.defaultAgent = defaultAgent
        self.claudeDefaults = claudeDefaults
        self.codexDefaults = codexDefaults
        self.phone = phone
    }

    /// Files written before Codex, the supervisor, the agent defaults or phone approvals
    /// existed lack those fields: no Codex until one is found, the supervisor starts off
    /// with the standard limits, and the rest is unset.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        projectRoots = try container.decode([String].self, forKey: .projectRoots)
        projectSourceDetails = try container.decodeIfPresent([ProjectSource].self, forKey: .projectSourceDetails)
        explicitProjects = try container.decodeIfPresent(Bool.self, forKey: .explicitProjects)
        ntfy = try container.decode(NtfyConfig.self, forKey: .ntfy)
        claudePath = try container.decode(String.self, forKey: .claudePath)
        tmuxPath = try container.decode(String.self, forKey: .tmuxPath)
        codexPath = try container.decodeIfPresent(String.self, forKey: .codexPath)
        supervisor = try container.decodeIfPresent(SupervisorConfig.self, forKey: .supervisor) ?? .standard
        defaultAgent = try container.decodeIfPresent(AgentKind.self, forKey: .defaultAgent)
        claudeDefaults = try container.decodeIfPresent(AgentDefaults.self, forKey: .claudeDefaults)
        codexDefaults = try container.decodeIfPresent(AgentDefaults.self, forKey: .codexDefaults)
        phone = try container.decodeIfPresent(PhoneApprovalsConfig.self, forKey: .phone)
        housekeeping = try container.decodeIfPresent(HousekeepingConfig.self, forKey: .housekeeping)
        mcpOff = try container.decodeIfPresent([String: [String]].self, forKey: .mcpOff)
    }

    /// The servers of `agent` turned off in Octopod.
    public func mcpServersOff(_ agent: AgentKind) -> Set<String> {
        Set(mcpOff?[agent.rawValue] ?? [])
    }

    /// The same config with `names` as the servers of `agent` turned off in Octopod; an agent
    /// with none is dropped, and no list at all is nil.
    public func settingMcpOff(_ names: Set<String>, for agent: AgentKind) -> HostConfig {
        var copy = self
        var lists = mcpOff ?? [:]
        lists[agent.rawValue] = names.isEmpty ? nil : names.sorted()
        copy.mcpOff = lists.isEmpty ? nil : lists
        return copy
    }

    /// The defaults for `agent`'s new sessions.
    public func defaults(for agent: AgentKind) -> AgentDefaults {
        (agent == .codex ? codexDefaults : claudeDefaults) ?? AgentDefaults()
    }

    /// The first existing `codex` executable, if any.
    static func locateCodex(home: String, isExecutable: (String) -> Bool) -> String? {
        codexCandidates.map { expand($0, home: home) }.first(where: isExecutable)
    }

    /// The first-run config: `~/code`, a fresh ntfy topic that stays disabled until the user
    /// turns it on, and the first existing `claude` and `tmux` executables.
    public static func makeDefault(
        home: String,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) throws -> HostConfig {
        func resolve(_ name: String, _ candidates: [String]) throws -> String {
            guard let found = candidates.map({ expand($0, home: home) }).first(where: isExecutable) else {
                throw HostConfigError.executableNotFound(name)
            }
            return found
        }
        var ntfy = NtfyConfig.generate()
        ntfy.enabled = false
        return HostConfig(
            projectRoots: defaultProjectRoots,
            ntfy: ntfy,
            claudePath: try resolve("claude", claudeCandidates),
            tmuxPath: try resolve("tmux", tmuxCandidates),
            codexPath: locateCodex(home: home, isExecutable: isExecutable)
        )
    }

    public func validate() throws {
        for path in [claudePath, tmuxPath] + (codexPath.map { [$0] } ?? []) where !path.hasPrefix("/") {
            throw HostConfigError.notAbsolute(path)
        }
        try validateSources()
        if let problem = supervisor.problem {
            throw HostConfigError.invalidSupervisor(problem)
        }
        if defaultAgent == .unknown { throw HostConfigError.invalidDefault("defaultAgent") }
        for defaults in [claudeDefaults, codexDefaults].compactMap({ $0 }) {
            try defaults.validate()
        }
        try validateMcpOff()
    }

    /// Each list names an agent Octopod turns servers off for, and holds at most
    /// `McpServersOff.maxNames` names, each once and each a name `McpServersOff.isName` takes.
    private func validateMcpOff() throws {
        for (agent, names) in mcpOff ?? [:] {
            guard AgentKind(rawValue: agent).map(McpServersOff.supports) == true, names.count <= McpServersOff.maxNames,
                  Set(names).count == names.count, names.allSatisfy(McpServersOff.isName)
            else { throw HostConfigError.invalidMcpOff(agent) }
        }
    }

    public func projectRootURLs(home: String) -> [URL] {
        projectRoots.map { URL(fileURLWithPath: Self.expand($0, home: home)) }
    }

    static func expand(_ path: String, home: String) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home + path.dropFirst() }
        return path
    }

    /// Loads and validates the config. The file must be a regular file owned by this user
    /// (symlinks are refused); its mode is tightened to 0600. `home` is what clean-up's
    /// `~/…` rows open into; without one they stay as written (`HousekeepingRows.read`), which
    /// a load that only rewrites the file wants.
    public static func load(from url: URL, home: String? = nil) throws -> HostConfig {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw HostConfigError.invalidFile(url.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              fchmod(fd, 0o600) == 0,
              let data = try? handle.read(upToCount: maxFileBytes + 1), data.count <= maxFileBytes,
              let config = try? decoder(home: home).decode(HostConfig.self, from: data)
        else { throw HostConfigError.invalidFile(url.path) }
        try config.validate()
        return config
    }

    private static func decoder(home: String?) -> JSONDecoder {
        let decoder = JSONDecoder()
        if let home { decoder.userInfo[HousekeepingConfig.homeKey] = home }
        return decoder
    }

    /// Writes the config atomically with mode 0600; never one too large for `load`.
    public func save(to url: URL) throws {
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.maxFileBytes else { throw HostConfigError.tooLarge(url.path) }
        let temporary = url.path + ".tmp-" + UUID().uuidString
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HostConfigError.writeFailed(url.path) }
        defer { close(fd) }
        try HostPaths.writeAll(data, fd: fd, path: temporary)
        guard rename(temporary, url.path) == 0 else {
            unlink(temporary)
            throw HostConfigError.writeFailed(url.path)
        }
    }

    /// Loads the config, or creates and saves the first-run default when there is none.
    /// A loaded config without `codexPath` gets the first existing `codex`, saved best effort.
    public static func loadOrCreate(
        at url: URL,
        home: String,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) throws -> HostConfig {
        var info = stat()
        guard lstat(url.path, &info) != 0, errno == ENOENT else {
            var loaded = try load(from: url, home: home)
            if loaded.codexPath == nil, let codex = locateCodex(home: home, isExecutable: isExecutable) {
                loaded.codexPath = codex
                try? loaded.save(to: url)
            }
            return loaded
        }
        let config = try makeDefault(home: home, isExecutable: isExecutable)
        try config.save(to: url)
        return config
    }
}

/// A model and effort for an agent's new sessions. Checked here for shape only; the host
/// checks them against the agent's model list when it starts a session.
public struct AgentDefaults: Codable, Sendable, Equatable {
    public var model: String?
    public var effort: String?

    public init(model: String? = nil, effort: String? = nil) {
        self.model = model
        self.effort = effort
    }

    /// Each value 1 to 64 bytes of `[A-Za-z0-9._[]-]`.
    func validate() throws {
        for (name, value) in [("model", model), ("effort", effort)] {
            guard let value else { continue }
            guard (1...64).contains(value.utf8.count), value.wholeMatch(of: /[A-Za-z0-9._\[\]-]+/) != nil else {
                throw HostConfigError.invalidDefault(name)
            }
        }
    }
}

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
    /// A default agent, model or effort is not one the host can use.
    case invalidDefault(String)
}

/// The host's settings, stored as JSON with mode 0600.
public struct HostConfig: Codable, Sendable, Equatable {
    public static let defaultProjectRoots = ["~/code"]
    static let maxFileBytes = 65_536
    static let claudeCandidates = ["~/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
    static let tmuxCandidates = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]

    /// Directories whose git children are the startable projects. `~` means the home directory.
    public var projectRoots: [String]
    public var ntfy: NtfyConfig
    /// Absolute path of the `claude` executable, resolved at first run.
    public var claudePath: String
    /// Absolute path of the `tmux` executable, resolved at first run.
    public var tmuxPath: String
    /// The agent New Session preselects; `nil` (and configs that predate it) is Claude.
    public var defaultAgent: AgentKind?
    /// Model and effort for new sessions per agent; `nil` leaves the agent's own defaults.
    public var claudeDefaults: AgentDefaults?
    public var codexDefaults: AgentDefaults?
    /// "Approve from phone"; nil until the user first turns it on.
    public var phone: PhoneApprovalsConfig?

    public init(
        projectRoots: [String], ntfy: NtfyConfig, claudePath: String, tmuxPath: String,
        defaultAgent: AgentKind? = nil, claudeDefaults: AgentDefaults? = nil, codexDefaults: AgentDefaults? = nil,
        phone: PhoneApprovalsConfig? = nil
    ) {
        self.projectRoots = projectRoots
        self.ntfy = ntfy
        self.claudePath = claudePath
        self.tmuxPath = tmuxPath
        self.defaultAgent = defaultAgent
        self.claudeDefaults = claudeDefaults
        self.codexDefaults = codexDefaults
        self.phone = phone
    }

    /// The defaults for `agent`'s new sessions.
    public func defaults(for agent: AgentKind) -> AgentDefaults {
        (agent == .codex ? codexDefaults : claudeDefaults) ?? AgentDefaults()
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
            tmuxPath: try resolve("tmux", tmuxCandidates)
        )
    }

    public func validate() throws {
        for path in [claudePath, tmuxPath] where !path.hasPrefix("/") {
            throw HostConfigError.notAbsolute(path)
        }
        for root in projectRoots where !(root.hasPrefix("/") || root == "~" || root.hasPrefix("~/")) {
            throw HostConfigError.notAbsolute(root)
        }
        if defaultAgent == .unknown { throw HostConfigError.invalidDefault("defaultAgent") }
        for defaults in [claudeDefaults, codexDefaults].compactMap({ $0 }) {
            try defaults.validate()
        }
    }

    public func projectRootURLs(home: String) -> [URL] {
        projectRoots.map { URL(fileURLWithPath: Self.expand($0, home: home)) }
    }

    private static func expand(_ path: String, home: String) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home + path.dropFirst() }
        return path
    }

    /// Loads and validates the config. The file must be a regular file owned by this user
    /// (symlinks are refused); its mode is tightened to 0600.
    public static func load(from url: URL) throws -> HostConfig {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw HostConfigError.invalidFile(url.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              fchmod(fd, 0o600) == 0,
              let data = try? handle.read(upToCount: maxFileBytes + 1), data.count <= maxFileBytes,
              let config = try? JSONDecoder().decode(HostConfig.self, from: data)
        else { throw HostConfigError.invalidFile(url.path) }
        try config.validate()
        return config
    }

    /// Writes the config atomically with mode 0600.
    public func save(to url: URL) throws {
        let data = try JSONEncoder().encode(self)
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
    public static func loadOrCreate(
        at url: URL,
        home: String,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) throws -> HostConfig {
        var info = stat()
        guard lstat(url.path, &info) != 0, errno == ENOENT else {
            return try load(from: url)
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

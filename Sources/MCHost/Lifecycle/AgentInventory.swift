import Darwin
import Foundation
import MCProtocol

/// What one probe of an agent CLI found (research lifecycle.md §5).
struct AgentProbe: Sendable, Equatable {
    var agent: AgentKind
    var path: String?
    var version: AgentVersion?
    var loggedIn: Bool?
    var loginExpiresAt: Date?
    var latestVersion: AgentVersion?
    var catalog: ModelCatalog
    /// Why an agent that answered `--version` cannot be used: a Codex outside the one
    /// supported minor (`CodexVersionGate`). Words for the user.
    var unusableReason: String?

    var installed: Bool { path != nil }
    var usable: Bool { version != nil && unusableReason == nil }
    /// Codex only: `~/.codex/version.json` names a newer release.
    var updateAvailable: Bool? {
        guard let latestVersion, let version else { return nil }
        return latestVersion > version
    }
}

/// Finds the agent CLIs and asks them, read-only, for their version, sign-in and (Codex)
/// models. Every call goes through the runner, which bounds its time and output; every
/// answer is checked before use. The result is cached until the next `refresh`.
public actor AgentInventory {
    /// Where the inventory looks, injectable for tests.
    public struct Environment: Sendable {
        let home: String
        let isExecutable: @Sendable (String) -> Bool
        let readFile: @Sendable (String, Int) -> Data?
        /// The login shell's `PATH`, searched after the well-known locations.
        let searchPath: @Sendable () async -> String?

        public init(
            home: String,
            isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
            readFile: @escaping @Sendable (String, Int) -> Data? = BoundedFile.read,
            searchPath: @escaping @Sendable () async -> String? = { nil }
        ) {
            self.home = home
            self.isExecutable = isExecutable
            self.readFile = readFile
            self.searchPath = searchPath
        }
    }

    static let agents: [AgentKind] = [.claude, .codex]
    static let wellKnownDirectories = ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
    static let maxSearchDirectories = 32
    static let maxVersionFileBytes = 65_536

    private let runner: any ProcessRunning
    private let environment: Environment
    private let configured: [AgentKind: String]
    private var probes: [AgentKind: AgentProbe] = [:]
    /// Counts the sign-in states learned elsewhere, per agent: a probe that began before the
    /// latest of them does not overwrite it (`settled`).
    private var told: [AgentKind: Int] = [:]
    /// Versions whose Codex model list was read (it is read again after an update).
    private var modelsReadFor: AgentVersion?

    public init(runner: any ProcessRunning, environment: Environment, configured: [AgentKind: String] = [:]) {
        self.runner = runner
        self.environment = environment
        self.configured = configured
    }

    /// The last probe of every agent, Claude first; empty before the first `refresh`.
    func current() -> [AgentProbe] {
        Self.agents.compactMap { probes[$0] }
    }

    func probe(_ agent: AgentKind) -> AgentProbe? {
        probes[agent]
    }

    /// The model list for `agent`: Codex's last read catalog, else the curated one.
    func catalog(for agent: AgentKind) -> ModelCatalog {
        probes[agent]?.catalog ?? .curated(for: agent)
    }

    /// Records a sign-in state learned elsewhere (a hook, a finished login).
    func setLoggedIn(_ agent: AgentKind, _ loggedIn: Bool) {
        told[agent, default: 0] += 1
        probes[agent]?.loggedIn = loggedIn
    }

    /// A probe's answer for the sign-in, unless a newer state was told while it ran
    /// (`told` moved past `before`): then the told state stands.
    private func settled(_ probed: Bool?, agent: AgentKind, before: Int) -> Bool? {
        guard told[agent, default: 0] != before else { return probed }
        return probes[agent]?.loggedIn ?? probed
    }

    /// Asks only Claude's `claude auth status` again, at the path last probed, and records
    /// the answer. Nil (and nothing recorded) when Claude was never probed or did not answer.
    func refreshClaudeAuth() async -> Bool? {
        guard let path = probes[.claude]?.path else { return nil }
        let before = told[.claude, default: 0]
        let (answer, expires) = await claudeAuth(path)
        guard let answer, let loggedIn = settled(answer, agent: .claude, before: before) else { return nil }
        probes[.claude]?.loggedIn = loggedIn
        probes[.claude]?.loginExpiresAt = expires
        return loggedIn
    }

    @discardableResult
    func refresh() async -> [AgentProbe] {
        for agent in Self.agents {
            let before = told[agent, default: 0]
            var probe = await probe(agent, previous: probes[agent])
            probe.loggedIn = settled(probe.loggedIn, agent: agent, before: before)
            probes[agent] = probe
        }
        return current()
    }

    private func probe(_ agent: AgentKind, previous: AgentProbe?) async -> AgentProbe {
        var probe = AgentProbe(agent: agent, catalog: previous?.catalog ?? .curated(for: agent))
        guard let path = await locate(agent) else { return probe }
        probe.path = path
        guard let version = await version(of: path) else { return probe }
        probe.version = version
        if agent == .claude {
            (probe.loggedIn, probe.loginExpiresAt) = await claudeAuth(path)
        } else {
            probe.unusableReason = Self.unsupportedCodex(version)
            probe.loggedIn = await exitState(path, ["login", "status"])
            probe.latestVersion = codexLatestVersion()
            if modelsReadFor != version, let catalog = await codexModels(path) {
                probe.catalog = catalog
                modelsReadFor = version
            }
        }
        return probe
    }

    // MARK: Locating

    /// The agent sessions launch: the configured executable when the config names one (an
    /// absolute path that is executable, else none: not installed), and only otherwise the
    /// first one found in the well-known folders and the login shell's `PATH`. So the
    /// inventory never reports an agent other than the one a launch runs.
    func locate(_ agent: AgentKind) async -> String? {
        if let path = configured[agent] { return path.hasPrefix("/") && environment.isExecutable(path) ? path : nil }
        let name = agent.rawValue
        let pathDirectories = (await environment.searchPath() ?? "").split(separator: ":").map(String.init)
        let directories = Self.wellKnownDirectories.map(expand) + pathDirectories.prefix(Self.maxSearchDirectories)
        return directories.map { $0 + "/" + name }.first { $0.hasPrefix("/") && environment.isExecutable($0) }
    }

    private func expand(_ path: String) -> String {
        path.hasPrefix("~/") ? environment.home + path.dropFirst() : path
    }

    // MARK: Asking

    private func run(_ path: String, _ args: [String]) async -> ProcessResult? {
        try? await runner.run(URL(fileURLWithPath: path), args, stdin: nil)
    }

    private func version(of path: String) async -> AgentVersion? {
        guard let result = await run(path, ["--version"]), result.status == 0 else { return nil }
        return AgentVersion.parse(String(decoding: result.stdout.prefix(AgentVersion.maxTextBytes), as: UTF8.self))
    }

    /// Why a Codex of `version` cannot be used, or nil when Octopod supports it (spec §4.3,
    /// R10): "Octopod supports Codex 0.172; this Mac has 0.180.0".
    static func unsupportedCodex(_ version: AgentVersion) -> String? {
        guard case .failure = CodexVersionGate.check(versionOutput: version.description) else { return nil }
        return "Octopod supports Codex \(CodexVersionGate.supported); this Mac has \(version.description)"
    }

    /// Exit 0 is signed in, exit 1 signed out (both CLIs); anything else is unknown.
    private func exitState(_ path: String, _ args: [String]) async -> Bool? {
        guard let result = await run(path, args) else { return nil }
        return Self.signInState(status: result.status)
    }

    static func signInState(status: Int32) -> Bool? {
        switch status {
        case 0: true
        case 1: false
        default: nil
        }
    }

    /// `claude auth status --json`: only `loggedIn` and `loginExpiresAt` are read.
    private func claudeAuth(_ path: String) async -> (Bool?, Date?) {
        guard let result = await run(path, ["auth", "status", "--json"]) else { return (nil, nil) }
        return Self.claudeAuth(status: result.status, json: result.stdout)
    }

    static func claudeAuth(status: Int32, json: Data) -> (Bool?, Date?) {
        guard let state = signInState(status: status) else { return (nil, nil) }
        let object = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any]
        guard state, object?["loggedIn"] as? Bool != false else { return (false, nil) }
        let expires = (object?["loginExpiresAt"] as? String).flatMap(isoDate)
        return (true, expires)
    }

    static func isoDate(_ text: String) -> Date? {
        guard text.utf8.count <= 64 else { return nil }
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) { return date }
        return try? Date.ISO8601FormatStyle().parse(text)
    }

    /// `latest_version` from `~/.codex/version.json`, which Codex refreshes itself.
    private func codexLatestVersion() -> AgentVersion? {
        let path = environment.home + "/.codex/version.json"
        guard let data = environment.readFile(path, Self.maxVersionFileBytes),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let latest = object["latest_version"] as? String, latest.utf8.count <= 64
        else { return nil }
        return AgentVersion.parse(latest)
    }

    private func codexModels(_ path: String) async -> ModelCatalog? {
        guard let result = await run(path, ["debug", "models"]), result.status == 0 else { return nil }
        return CodexModelList.parse(result.stdout)
    }
}

/// Reads a small regular file owned by anyone, never through a symlink.
public enum BoundedFile {
    /// The file's bytes, or nil when it is missing, not a regular file or over `limit`.
    @Sendable public static func read(_ path: String, limit: Int) -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let data = try? handle.read(upToCount: limit + 1), data.count <= limit
        else { return nil }
        return data
    }
}

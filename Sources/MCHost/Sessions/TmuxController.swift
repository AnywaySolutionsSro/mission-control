import Foundation

public enum TmuxError: Error, Equatable, Sendable {
    case invalidSessionName(String)
    case invalidEnvironmentKey(String)
    case emptyCommand
    /// A start folder that is not an absolute path, or holds `#`: tmux expands formats
    /// (`#{…}`, `#(…)` runs a command) in the folder it is given.
    case invalidDirectory
    case commandFailed(status: Int32, stderr: String)
    case undecodableOutput
}

/// Drives one dedicated tmux server: it starts, lists and kills sessions (terminal
/// hand-offs, sign-in windows, terminals from before the update). It never types into a
/// pane or reads one's screen. Every call is an argument array.
public struct TmuxController: Sendable {
    private let runner: ProcessRunning
    private let tmux: URL
    private let server: String
    let sleep: @Sendable (Duration) async throws -> Void
    /// The app's own environment, whose agent and secret variables a session must not inherit
    /// (empty: nothing to scrub, as in tests).
    private let appEnvironment: [String: String]
    /// Whether to scrub the tmux server's global environment before each new session.
    private let scrubsServerEnvironment: Bool
    /// The configuration the server runs with instead of the user's (`TmuxLockdown`); nil
    /// leaves tmux its own (tests, and the private sign-in server).
    private let lockedConfig: URL?
    /// How the server's socket is looked at (`serverIsAbsent`).
    private let socket: TmuxSocketProbe

    public init(
        runner: ProcessRunning,
        tmux: URL,
        server: String,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        appEnvironment: [String: String] = [:],
        scrubsServerEnvironment: Bool = false,
        lockedConfig: URL? = nil,
        socket: TmuxSocketProbe = .assumeLive
    ) {
        self.socket = socket
        self.lockedConfig = lockedConfig
        self.appEnvironment = appEnvironment
        self.scrubsServerEnvironment = scrubsServerEnvironment
        self.runner = runner
        self.tmux = tmux
        self.server = server
        self.sleep = sleep
    }

    public func start(name: String, cwd: URL, env: [String: String], command: [String]) async throws {
        try Self.validate(name: name)
        guard !command.isEmpty else { throw TmuxError.emptyCommand }
        guard Self.isSafeDirectory(cwd.path) else { throw TmuxError.invalidDirectory }
        var args = await lockdown() + ["new-session", "-d", "-s", name, "-c", cwd.path]
        for (key, value) in env.sorted(by: { $0.key < $1.key }) {
            guard Self.isValidEnvironmentKey(key) else { throw TmuxError.invalidEnvironmentKey(key) }
            args += ["-e", "\(key)=\(value)"]
        }
        args.append("--")
        args += await scrubPrefix(env: env)
        args += command
        try await execute(args)
        await unbindRemainingTables()
    }

    /// `-f <config>` for the command that may start the server, after applying the same
    /// file to a server that is already running (one an earlier build started without it).
    /// A server that is not running yet refuses `source-file`; that is expected.
    private func lockdown() async -> [String] {
        guard let lockedConfig else { return [] }
        _ = try? await execute(["source-file", lockedConfig.path])
        return ["-f", lockedConfig.path]
    }

    /// The locked file names the key tables tmux is known to bind keys in. Whatever table
    /// the running tmux still lists a binding in (a newer release adds one now and then) is
    /// emptied as well, so "no key bindings" holds for the tmux that is installed.
    private func unbindRemainingTables() async {
        guard lockedConfig != nil, let listing = try? await execute(["list-keys"]) else { return }
        let lines = String(decoding: listing.stdout, as: UTF8.self).split(separator: "\n")
        let tables = Set(lines.compactMap(TmuxLockdown.keyTable)).sorted()
        for table in tables {
            _ = try? await execute(["unbind-key", "-a", "-T", table])
        }
        // A table of the locked file emptied here held the wheel's bindings too: back they go.
        guard tables.contains(where: TmuxLockdown.keyTables.contains) else { return }
        for binding in TmuxLockdown.bindings {
            _ = try? await execute(binding)
        }
    }

    /// Applies the locked file to a server already running, when the host starts: sessions an
    /// earlier build started get the current bindings without waiting for a new session.
    public func relock() async {
        guard lockedConfig != nil else { return }
        _ = await lockdown()
        await unbindRemainingTables()
    }

    /// What goes in front of every command a new session's pane runs: `/usr/bin/env -u …` for each leaked variable, so
    /// the command runs without them even if the server's environment still has them.
    /// `env` are the variables the session is given on purpose: never removed, and its `PATH`
    /// is set here too, because tmux runs a new pane with the PATH of the process that asked
    /// for it (the app's, the bare launchd one) whatever `-e PATH=` says. Empty when there is
    /// nothing to remove or set.
    func scrubPrefix(env: [String: String]) async -> [String] {
        let leaked = await scrubbedNames(keeping: Set(env.keys))
        let path = env["PATH"].map { ["PATH=" + $0] } ?? []
        guard !leaked.isEmpty || !path.isEmpty else { return [] }
        return ["/usr/bin/env"] + leaked.flatMap { ["-u", $0] } + path
    }

    /// Agent and secret variables that must not reach a session: a host started from inside an
    /// agent session (or a terminal holding tokens) must not pass `CLAUDE_CODE_CHILD_SESSION`
    /// (it turns off transcript saving), messaging tokens or keys to the sessions it starts.
    static func isLeakedVariable(_ name: String) -> Bool {
        let upper = name.uppercased()
        if upper.hasPrefix("MC_") { return false }
        // The agents' own scrub (`AgentEnvironment`): their variables, their providers' keys
        // and addresses, and `AI_AGENT`, which names the agent the host was started from
        // (Claude Code 2.1.332 sets it). Here without case, and with every secret besides.
        let markers = ["TOKEN", "SECRET", "PASSWORD", "API_KEY", "APIKEY"]
        return AgentEnvironment.strippedPrefixes.contains { upper.hasPrefix($0) }
            || AgentEnvironment.strippedSuffixes.contains { upper.hasSuffix($0) } || markers.contains { upper.contains($0) }
    }

    /// The leaked names in the app's environment and (when enabled) the server's global one,
    /// minus `keeping`; removes them from the server's global environment along the way.
    private func scrubbedNames(keeping: Set<String>) async -> [String] {
        var names = Set(appEnvironment.keys.filter(Self.isLeakedVariable))
        if scrubsServerEnvironment, let listing = try? await execute(["show-environment", "-g"]) {
            let serverNames = String(decoding: listing.stdout, as: UTF8.self)
                .split(separator: "\n")
                .compactMap { line -> String? in
                    let name = line.split(separator: "=", maxSplits: 1).first.map(String.init) ?? ""
                    return name.hasPrefix("-") || !Self.isLeakedVariable(name) ? nil : name
                }
            for name in serverNames where Self.isValidEnvironmentKey(name) {
                _ = try? await execute(["set-environment", "-g", "-u", name])
                names.insert(name)
            }
        }
        return names.subtracting(keeping).filter(Self.isValidEnvironmentKey).sorted()
    }

    public func kill(name: String) async throws {
        try Self.validate(name: name)
        try await execute(["kill-session", "-t", Self.sessionTarget(name)])
    }

    /// Session names on this server. A server that is not running has no sessions: tmux
    /// says "no server running", or that its socket is not there ("error connecting to …
    /// (No such file or directory)"). Any other failure to connect (permission denied, a
    /// socket that is not one) says nothing about the sessions, and throws.
    public func list() async throws -> [String] {
        try await listing(["list-sessions", "-F", "#{session_name}"]).split(separator: "\n").map(String.init)
    }

    /// Every pane of every session on this server (`TmuxPane`). A server that is not running
    /// has none.
    public func panes() async throws -> [TmuxPane] {
        TmuxPane.parse(try await listing(["list-panes", "-a", "-F", TmuxPane.format]))
    }

    /// The ids (`$<n>`) of the sessions on this server. A server that is not running has none.
    public func sessionIds() async throws -> [String] {
        try await listing(["list-sessions", "-F", "#{session_id}"]).split(separator: "\n").map(String.init)
    }

    /// Kills the session whose id is `id` (`$<n>`), and no other: tmux never reuses an id
    /// while its server runs.
    public func kill(sessionId id: String) async throws {
        guard Self.isSessionId(id) else { throw TmuxError.invalidSessionName(id) }
        try await execute(["kill-session", "-t", id])
    }

    /// `$` and 1 to 12 digits.
    static func isSessionId(_ id: String) -> Bool {
        let digits = id.utf8.dropFirst()
        return id.hasPrefix("$") && (1...12).contains(digits.count) && digits.allSatisfy { (zero...nine).contains($0) }
    }

    /// Where this server's socket may be: under `$TMUX_TMPDIR` of the app's environment when
    /// it names a folder, and under `/tmp`, each `tmux-<uid>/<server>`, as tmux puts it.
    public var socketPaths: [String] {
        let tail = "/tmux-\(getuid())/" + server
        let moved = appEnvironment["TMUX_TMPDIR"].flatMap { $0.isEmpty || $0 == "/tmp" ? nil : $0 + tail }
        return (moved.map { [$0] } ?? []) + ["/tmp" + tail]
    }

    /// No tmux server can be running: at none of `socketPaths` does a socket take a
    /// connection (none is there, or each refuses: a stale file). Any other answer, a
    /// connection or an error that says nothing, means a server may run. tmux's program is
    /// not looked at.
    public func serverIsAbsent() -> Bool {
        socketPaths.allSatisfy { socket.state($0) == .absent }
    }

    /// What a listing printed; empty when no server runs.
    private func listing(_ args: [String]) async throws -> String {
        let result = try await runner.run(tmux, ["-L", server] + args, stdin: nil)
        guard result.status == 0 else {
            let message = String(decoding: result.stderr, as: UTF8.self)
            if Self.saysNoServer(message) { return "" }
            throw TmuxError.commandFailed(status: result.status, stderr: message)
        }
        return try Self.decode(result.stdout)
    }

    /// Whether tmux's error says that no server runs on the socket.
    static func saysNoServer(_ message: String) -> Bool {
        message.contains("no server running")
            || message.contains("error connecting to") && message.contains("(No such file or directory)")
    }

    /// The PID of each pane's process in the session (ports: the roots of its process tree).
    /// Lines that are not a positive number are skipped.
    public func panePIDs(name: String) async throws -> [Int32] {
        try Self.validate(name: name)
        let result = try await execute(["list-panes", "-s", "-t", Self.sessionTarget(name), "-F", "#{pane_pid}"])
        return try Self.decode(result.stdout).split(separator: "\n").compactMap { Int32($0) }.filter { $0 > 0 }
    }

    @discardableResult
    func execute(_ args: [String]) async throws -> ProcessResult {
        let result = try await runner.run(tmux, ["-L", server] + args, stdin: nil)
        guard result.status == 0 else {
            throw TmuxError.commandFailed(status: result.status, stderr: String(decoding: result.stderr, as: UTF8.self))
        }
        return result
    }

    /// `=name` matches the session exactly; a bare name falls back to prefix matching,
    /// which could hit another session.
    private static func sessionTarget(_ name: String) -> String { "=" + name }

    private static func decode(_ data: Data) throws -> String {
        guard let text = String(data: data, encoding: .utf8) else { throw TmuxError.undecodableOutput }
        return text
    }

    /// Session names stay in `[A-Za-z0-9_-]`, not starting with `-`: `.` and `:` are tmux target separators.
    static func validate(name: String) throws {
        guard !name.isEmpty, !name.hasPrefix("-"), name.utf8.allSatisfy({ isWordByte($0) || $0 == dash }) else {
            throw TmuxError.invalidSessionName(name)
        }
    }

    /// An absolute path without `#` and without control characters: tmux reads the folder of
    /// `-c` as a format, where `#(…)` would run a command.
    static func isSafeDirectory(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.contains("#")
            && !path.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    /// `[A-Za-z_][A-Za-z0-9_]*`
    static func isValidEnvironmentKey(_ key: String) -> Bool {
        guard let first = key.utf8.first, !(zero...nine).contains(first) else { return false }
        return key.utf8.allSatisfy(isWordByte)
    }

    private static let dash = UInt8(ascii: "-")
    private static let zero = UInt8(ascii: "0")
    private static let nine = UInt8(ascii: "9")

    private static func isWordByte(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (zero...nine).contains(byte)
            || byte == UInt8(ascii: "_")
    }
}

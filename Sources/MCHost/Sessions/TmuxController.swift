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
    /// The pane did not show what a typed command needs to see first; nothing was typed.
    case screenNotReady
}

/// The named keys the host ever presses on its own. Nothing else is sent as a key name.
public enum TmuxKey: String, Sendable, Equatable {
    case up = "Up"
    case down = "Down"
    case enter = "Enter"
    case escape = "Escape"
    case left = "Left"
    case right = "Right"
    case ctrlX = "C-x"
    case ctrlS = "C-s"
    /// Deletes back to the start of the row in Claude Code's input box (`ClaudeInputBox`).
    case ctrlU = "C-u"

    /// Claude Code's `chat:sendNow` as `Ctrl+X Ctrl+S`: its `Ctrl+Enter` binding needs
    /// extended keys, which reach it through tmux as a plain `Enter` (that only queues).
    public static let sendNow: [TmuxKey] = [.ctrlX, .ctrlS]
}

/// Drives one dedicated tmux server. Every call is an argument array.
///
/// Everything that types into a pane (text, interrupts, dialog answers) runs through one
/// `KeystrokeQueue`, per session, so two of them never interleave.
public struct TmuxController: Sendable {
    /// Between the text and its `Enter`: an `Enter` sent at once does not submit.
    public static let defaultEnterDelay: Duration = .milliseconds(500)

    private let runner: ProcessRunning
    private let tmux: URL
    private let server: String
    private let enterDelay: Duration
    let sleep: @Sendable (Duration) async throws -> Void
    private let bufferName: @Sendable () -> String
    private let keystrokes: KeystrokeQueue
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
        enterDelay: Duration = TmuxController.defaultEnterDelay,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        bufferName: @escaping @Sendable () -> String = { "mc-" + UUID().uuidString.lowercased() },
        keystrokes: KeystrokeQueue = KeystrokeQueue(),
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
        self.enterDelay = enterDelay
        self.sleep = sleep
        self.bufferName = bufferName
        self.keystrokes = keystrokes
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

    /// What goes in front of every command a session's pane runs (a new session, and a
    /// respawn for a restart or resume): `/usr/bin/env -u …` for each leaked variable, so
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

    /// Types `text`, waits `enterDelay`, then presses `Enter` in a separate call (a combined
    /// call does not submit). One line goes as literal keys; text with a line break goes
    /// through a tmux buffer as one bracketed paste, because a typed newline submits early.
    /// Empty text presses only `Enter`, for answering a prompt in the session.
    public func sendText(name: String, text: String) async throws {
        let enterDelay = enterDelay
        try await withKeyboard(name: name) { keyboard in
            if !text.isEmpty {
                try await keyboard.type(text)
                try await keyboard.pause(enterDelay)
            }
            try await keyboard.press(.enter)
        }
    }

    /// Claude only: types `text` like `sendText`, then presses "send now" instead of `Enter`.
    /// Empty text presses only the chord, which sends what Claude already has queued.
    public func sendNow(name: String, text: String) async throws {
        let enterDelay = enterDelay
        try await withKeyboard(name: name) { keyboard in
            if !text.isEmpty {
                try await keyboard.type(text)
                try await keyboard.pause(enterDelay)
            }
            try await keyboard.press(TmuxKey.sendNow)
        }
    }

    /// `sendText` for a command the host types by itself: under the session's keystroke
    /// queue the screen is read first, and unless `ready` accepts it nothing is typed and
    /// `TmuxError.screenNotReady` is thrown. So the command's Enter never lands on a dialog.
    public func sendCommand(name: String, text: String, ready: @escaping @Sendable (String) -> Bool) async throws {
        let enterDelay = enterDelay
        try await withKeyboard(name: name) { keyboard in
            guard ready(try await keyboard.screen()) else { throw TmuxError.screenNotReady }
            try await keyboard.type(text)
            try await keyboard.pause(enterDelay)
            try await keyboard.press(.enter)
        }
    }

    public func interrupt(name: String) async throws {
        try await withKeyboard(name: name) { try await $0.press(.escape) }
    }

    /// Runs `body` with this session's keyboard to itself: no other keystrokes reach the
    /// pane until it returns.
    func withKeyboard<T: Sendable>(
        name: String, _ body: @escaping @Sendable (PaneKeyboard) async throws -> T
    ) async throws -> T {
        try Self.validate(name: name)
        let keyboard = PaneKeyboard(controller: self, name: name)
        return try await keystrokes.run(name) {
            // A pane scrolled back (copy mode: the locked file's wheel, `TmuxLockdown`) would
            // swallow every key: it is brought back to the live screen first. No mode is a no-op.
            if self.lockedConfig != nil {
                _ = try? await self.execute(["copy-mode", "-q", "-t", Self.paneTarget(name)])
            }
            return try await body(keyboard)
        }
    }

    fileprivate func pressKey(_ key: TmuxKey, name: String) async throws {
        try await pressKeys([key], name: name)
    }

    /// Several keys in one `send-keys`, in order (a chord).
    fileprivate func pressKeys(_ keys: [TmuxKey], name: String) async throws {
        try await execute(["send-keys", "-t", Self.paneTarget(name)] + keys.map(\.rawValue))
    }

    fileprivate func typeText(_ text: String, name: String) async throws {
        guard text.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" }) else {
            try await execute(["send-keys", "-t", Self.paneTarget(name), "-l", "--", text])
            return
        }
        // On stdin, never an argument or a temporary file; `-d` deletes the buffer once pasted.
        let buffer = bufferName()
        try await execute(["load-buffer", "-b", buffer, "-"], stdin: Data(text.utf8))
        do {
            try await execute(["paste-buffer", "-p", "-d", "-b", buffer, "-t", Self.paneTarget(name)])
        } catch {
            _ = try? await execute(["delete-buffer", "-b", buffer])
            throw error
        }
    }

    /// The pane's visible screen, without history.
    fileprivate func screen(name: String) async throws -> String {
        let result = try await execute(["capture-pane", "-p", "-t", Self.paneTarget(name)])
        return try Self.decode(result.stdout)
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

    /// The last `lines` of the pane. `joined` undoes the terminal's line wrapping (`-J`).
    public func capture(name: String, lines: Int, joined: Bool = false) async throws -> String {
        try Self.validate(name: name)
        let clamped = min(max(lines, 1), Self.maxCaptureLines)
        let result = try await execute(
            ["capture-pane", "-t", Self.paneTarget(name), "-p"] + (joined ? ["-J"] : []) + ["-S", "-\(clamped)"])
        return try Self.decode(result.stdout)
    }

    /// The pane's width in columns, nil when tmux answers something else.
    public func paneWidth(name: String) async throws -> Int? {
        try Self.validate(name: name)
        let result = try await execute(["display-message", "-p", "-t", Self.paneTarget(name), "#{pane_width}"])
        return Int(try Self.decode(result.stdout).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The PID of each pane's process in the session (ports: the roots of its process tree).
    /// Lines that are not a positive number are skipped.
    public func panePIDs(name: String) async throws -> [Int32] {
        try Self.validate(name: name)
        let result = try await execute(["list-panes", "-s", "-t", Self.sessionTarget(name), "-F", "#{pane_pid}"])
        return try Self.decode(result.stdout).split(separator: "\n").compactMap { Int32($0) }.filter { $0 > 0 }
    }

    @discardableResult
    func execute(_ args: [String], stdin: Data? = nil) async throws -> ProcessResult {
        let result = try await runner.run(tmux, ["-L", server] + args, stdin: stdin)
        guard result.status == 0 else {
            throw TmuxError.commandFailed(status: result.status, stderr: String(decoding: result.stderr, as: UTF8.self))
        }
        return result
    }

    static let maxCaptureLines = 10_000

    /// `=name` matches the session exactly; a bare name falls back to prefix matching,
    /// which could hit another session.
    private static func sessionTarget(_ name: String) -> String { "=" + name }

    /// Pane commands need the exact session plus a trailing colon (`=name:`).
    static func paneTarget(_ name: String) -> String { "=" + name + ":" }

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

/// One session's pane, handed out by `TmuxController.withKeyboard` while the caller holds
/// that session's keystroke queue. Not serialized itself: use it only inside that block.
struct PaneKeyboard: Sendable {
    let controller: TmuxController
    let name: String

    func type(_ text: String) async throws { try await controller.typeText(text, name: name) }
    func press(_ key: TmuxKey) async throws { try await controller.pressKey(key, name: name) }
    func press(_ keys: [TmuxKey]) async throws { try await controller.pressKeys(keys, name: name) }
    func screen() async throws -> String { try await controller.screen(name: name) }
    func pause(_ duration: Duration) async throws { try await controller.sleep(duration) }
}

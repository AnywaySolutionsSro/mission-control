import Foundation

public enum TmuxError: Error, Equatable, Sendable {
    case invalidSessionName(String)
    case invalidEnvironmentKey(String)
    case emptyCommand
    case commandFailed(status: Int32, stderr: String)
    case undecodableOutput
}

/// Drives one dedicated tmux server. Every call is an argument array.
public struct TmuxController: Sendable {
    private let runner: ProcessRunning
    private let tmux: URL
    private let server: String

    public init(runner: ProcessRunning, tmux: URL, server: String = "mission-control") {
        self.runner = runner
        self.tmux = tmux
        self.server = server
    }

    public func start(name: String, cwd: URL, env: [String: String], command: [String]) async throws {
        try Self.validate(name: name)
        guard !command.isEmpty else { throw TmuxError.emptyCommand }
        var args = ["new-session", "-d", "-s", name, "-c", cwd.path]
        for (key, value) in env.sorted(by: { $0.key < $1.key }) {
            guard Self.isValidEnvironmentKey(key) else { throw TmuxError.invalidEnvironmentKey(key) }
            args += ["-e", "\(key)=\(value)"]
        }
        args.append("--")
        args += command
        try await execute(args)
    }

    /// Sends `text` literally, then `Enter` in a separate call (a combined call does not submit).
    /// Empty text presses only `Enter`, for answering a prompt in the session.
    public func sendText(name: String, text: String) async throws {
        try Self.validate(name: name)
        if !text.isEmpty {
            try await execute(["send-keys", "-t", Self.paneTarget(name), "-l", "--", text])
        }
        try await execute(["send-keys", "-t", Self.paneTarget(name), "Enter"])
    }

    public func interrupt(name: String) async throws {
        try Self.validate(name: name)
        try await execute(["send-keys", "-t", Self.paneTarget(name), "Escape"])
    }

    public func kill(name: String) async throws {
        try Self.validate(name: name)
        try await execute(["kill-session", "-t", Self.sessionTarget(name)])
    }

    /// Session names on this server. A server that is not running has no sessions.
    public func list() async throws -> [String] {
        let result = try await runner.run(tmux, ["-L", server, "list-sessions", "-F", "#{session_name}"], stdin: nil)
        guard result.status == 0 else {
            let message = String(decoding: result.stderr, as: UTF8.self)
            if message.contains("no server running") || message.contains("error connecting to") {
                return []
            }
            throw TmuxError.commandFailed(status: result.status, stderr: message)
        }
        return try Self.decode(result.stdout).split(separator: "\n").map(String.init)
    }

    public func capture(name: String, lines: Int) async throws -> String {
        try Self.validate(name: name)
        let clamped = min(max(lines, 1), Self.maxCaptureLines)
        let result = try await execute(["capture-pane", "-t", Self.paneTarget(name), "-p", "-S", "-\(clamped)"])
        return try Self.decode(result.stdout)
    }

    @discardableResult
    private func execute(_ args: [String]) async throws -> ProcessResult {
        let result = try await runner.run(tmux, ["-L", server] + args, stdin: nil)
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
    private static func paneTarget(_ name: String) -> String { "=" + name + ":" }

    private static func decode(_ data: Data) throws -> String {
        guard let text = String(data: data, encoding: .utf8) else { throw TmuxError.undecodableOutput }
        return text
    }

    /// Session names stay in `[A-Za-z0-9_-]`, not starting with `-`: `.` and `:` are tmux target separators.
    private static func validate(name: String) throws {
        guard !name.isEmpty, !name.hasPrefix("-"), name.utf8.allSatisfy({ isWordByte($0) || $0 == dash }) else {
            throw TmuxError.invalidSessionName(name)
        }
    }

    /// `[A-Za-z_][A-Za-z0-9_]*`
    private static func isValidEnvironmentKey(_ key: String) -> Bool {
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

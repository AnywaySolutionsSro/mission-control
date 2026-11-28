import Darwin
import Foundation

/// The `PATH` sessions start with: the one the user's login shell sets up.
///
/// An app launched from the Dock only has launchd's minimal `PATH`, so tools a project's
/// hooks need (node from Homebrew, nvm or fnm) would be missing. The user's shell runs once
/// as `<shell> -l -i -c <fixed script>`: an argument array, stdin at EOF, a hard deadline
/// and an output cap. The value is read between two markers (profiles may print noise) and
/// validated. Any failure falls back to the current `PATH` plus the Homebrew directories.
public struct LoginShellPath: Sendable {
    public static let fallbackShell = "/bin/zsh"
    public static let timeout: Duration = .seconds(5)
    public static let outputLimit = 64 << 10
    static let maxPathBytes = 32 << 10
    static let maxEntries = 512
    static let beginMarker = "__MC_LOGIN_PATH_BEGIN_5f2c9e__"
    static let endMarker = "__MC_LOGIN_PATH_END_5f2c9e__"
    /// A constant: nothing from outside ever reaches the shell's command line. `printenv`
    /// prints the exported, colon-separated value in every shell (fish keeps a list).
    static let script = "echo \(beginMarker); /usr/bin/printenv PATH; echo \(endMarker)"
    static let extraDirectories = ["/opt/homebrew/bin", "/usr/local/bin"]
    static let minimalPath = "/usr/bin:/bin:/usr/sbin:/sbin"

    private let runner: any ProcessRunning
    private let shell: String
    private let currentPath: String?
    private let timeout: Duration

    public init(
        runner: any ProcessRunning,
        shell: String,
        currentPath: String?,
        timeout: Duration = LoginShellPath.timeout
    ) {
        self.runner = runner
        self.shell = shell
        self.currentPath = currentPath
        self.timeout = timeout
    }

    /// The user's shell from the password database (checked against /etc/shells), a
    /// runner with the deadline and output cap, and this process's `PATH` for the fallback.
    public static func live() -> LoginShellPath {
        LoginShellPath(
            runner: SystemProcessRunner(timeout: timeout, outputLimit: outputLimit),
            shell: chooseShell(candidate: passwordDatabaseShell(), allowed: allowedShells(), isExecutable: { access($0, X_OK) == 0 }),
            currentPath: ProcessInfo.processInfo.environment["PATH"]
        )
    }

    /// Never fails and never takes much longer than the deadline. A failure is logged once.
    public func resolve(log: @Sendable (String) -> Void) async -> String {
        do {
            let result = try await runWithDeadline()
            // The exit status is not trusted either way: a valid value between the markers is.
            guard let raw = Self.extract(result.stdout), let path = Self.validate(raw) else {
                throw LoginShellPathError.noValidPath
            }
            return path
        } catch {
            let fallback = Self.fallback(currentPath: currentPath)
            log("host: could not read the login-shell PATH from \(shell) (\(error)); sessions use \(fallback)")
            return fallback
        }
    }

    private func runWithDeadline() async throws -> ProcessResult {
        let runner = runner
        let shell = URL(fileURLWithPath: shell)
        let timeout = timeout
        return try await withThrowingTaskGroup(of: ProcessResult.self) { group in
            group.addTask { try await runner.run(shell, ["-l", "-i", "-c", Self.script], stdin: nil) }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ProcessRunnerError.timedOut
            }
            // The loser is cancelled: the runner stops its process, the sleep ends.
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    // MARK: - Pieces, each tested alone

    static func passwordDatabaseShell() -> String? {
        getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) }
    }

    /// The shells listed in `file`; none when it cannot be read.
    static func allowedShells(file: String = "/etc/shells") -> Set<String> {
        parseShells((try? String(contentsOfFile: file, encoding: .utf8)) ?? "")
    }

    /// The absolute paths listed in /etc/shells; comments and blank lines skipped.
    static func parseShells(_ text: String) -> Set<String> {
        Set(text.split(whereSeparator: \.isNewline).compactMap { line in
            let entry = line.trimmingCharacters(in: .whitespaces)
            return entry.hasPrefix("/") ? entry : nil
        })
    }

    /// `candidate` when it is an absolute, listed, executable path; otherwise /bin/zsh.
    static func chooseShell(candidate: String?, allowed: Set<String>, isExecutable: (String) -> Bool) -> String {
        guard let candidate, candidate.hasPrefix("/"), !hasControlCharacters(candidate),
              allowed.contains(candidate), isExecutable(candidate)
        else { return fallbackShell }
        return candidate
    }

    /// The text between the last begin marker line and the end marker after it.
    static func extract(_ output: Data) -> String? {
        guard output.count <= outputLimit,
              let text = String(data: output, encoding: .utf8),
              let begin = text.range(of: beginMarker + "\n", options: .backwards),
              let end = text.range(of: "\n" + endMarker, range: begin.upperBound..<text.endIndex)
        else { return nil }
        return String(text[begin.upperBound..<end.lowerBound])
    }

    /// No control characters (newline, tab and NUL included) and a sane size. Empty and
    /// relative entries (`.`, `bin`) are dropped: they would resolve against the session's
    /// directory. Nil when nothing absolute is left or there are too many entries.
    static func validate(_ raw: String) -> String? {
        guard raw.utf8.count <= maxPathBytes, !hasControlCharacters(raw) else { return nil }
        let entries = raw.split(separator: ":").filter { $0.hasPrefix("/") }
        guard !entries.isEmpty, entries.count <= maxEntries else { return nil }
        return entries.joined(separator: ":")
    }

    /// Any C0 control (newline, tab and NUL included), DEL or C1 control.
    static func hasControlCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }
    }

    /// The current `PATH` (or a minimal one when it is unusable) plus the Homebrew directories.
    static func fallback(currentPath: String?) -> String {
        let entries = (currentPath.flatMap(validate) ?? minimalPath).split(separator: ":").map(String.init)
        return (entries + extraDirectories.filter { !entries.contains($0) }).joined(separator: ":")
    }
}

enum LoginShellPathError: Error, Equatable {
    case noValidPath
}

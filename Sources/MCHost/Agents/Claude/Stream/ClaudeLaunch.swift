import Foundation
import MCProtocol

/// The `claude -p` stream-json launch line (spec §4.2, as amended by §13).
///
/// Every value that reaches the argument array is checked first. A launch with any value that
/// fails its check is refused whole: `arguments` returns `[]` and `transportSpec` throws,
/// naming the value. No launch ever carries `--dangerously-skip-permissions`,
/// `--allow-dangerously-skip-permissions`, or a flag that trims what terminal `claude` loads
/// (`--bare`, `--settings`, `--setting-sources`, …; R8): a bypass session starts with
/// `--permission-mode bypassPermissions` alone, so nothing in the stream can switch any other
/// session into bypass, and a session loads the user's settings, plugins, skills, agents,
/// hooks, MCP servers and CLAUDE.md exactly as the terminal does.
enum ClaudeLaunch {
    /// The CLI the stream-json protocol was recorded with (R10). There is no maximum.
    static let minimumVersion = AgentVersion(major: 2, minor: 1, patch: 332)

    /// At most this many `--add-dir` folders; every path at most `maxPathBytes`.
    static let maxDirectories = 64
    static let maxPathBytes = 4_096
    /// A refused value is quoted in the failure, cleaned and cut to this.
    static let maxQuotedBytes = 80

    /// Variables a Claude child never inherits, on top of `AgentEnvironment`'s scrub: they
    /// select an API key, another endpoint or a parent Claude's state (`CLAUDECODE`,
    /// `CLAUDE_CODE_*`).
    static let strippedPrefixes = ["CLAUDE", "ANTHROPIC"]
    /// Kept although its prefix is stripped: the user's own config folder, as in their terminal.
    static let keptVariables: Set<String> = ["CLAUDE_CONFIG_DIR"]

    static let streamArguments = [
        "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
        "--include-partial-messages", "--replay-user-messages", "--permission-prompt-tool", "stdio",
    ]

    /// Claude's name for a mode, for `--permission-mode` and `set_permission_mode`. `rules`
    /// is `default` (R2, confirmed by P0): Claude asks, and Octopod's rules answer.
    static func modeValue(_ mode: PermissionMode) -> String {
        switch mode {
        case .rules: "default"
        case .acceptEdits: "acceptEdits"
        case .plan: "plan"
        case .bypass: "bypassPermissions"
        }
    }

    /// The arguments after the executable, or `[]` when any value is unsafe.
    static func arguments(_ spec: AgentLaunchSpec) -> [String] {
        (try? checkedArguments(spec)) ?? []
    }

    /// What the transport runs: the spec's executable (an absolute file path) in its working
    /// directory (likewise), with the spec's environment minus every `CLAUDE*` and
    /// `ANTHROPIC*` variable except `keptVariables`.
    static func transportSpec(_ spec: AgentLaunchSpec) throws(AgentFailure) -> TransportSpec {
        guard spec.agent == .claude else { throw .unsupported("not a Claude session") }
        try require(isSafeFile(spec.executable), "executable", spec.executable.path)
        try require(isSafeFile(spec.workingDirectory), "working directory", spec.workingDirectory.path)
        let arguments = try checkedArguments(spec)
        let environment = spec.environment.filter { name, _ in
            keptVariables.contains(name) || !strippedPrefixes.contains { name.hasPrefix($0) }
        }
        return TransportSpec(
            executable: spec.executable, arguments: arguments, environment: environment,
            workingDirectory: spec.workingDirectory)
    }

    /// The interactive command that continues the conversation in a terminal (the hand-off,
    /// §6.9), executable first; `[]` when the id or the executable is unsafe.
    static func terminalResume(executable: String, conversationId: String, mode: PermissionMode) -> [String] {
        guard isConversationId(conversationId), isSafePath(executable) else { return [] }
        return [executable, "--resume", conversationId, "--permission-mode", modeValue(mode)]
    }

    // MARK: Parts

    private static func checkedArguments(_ spec: AgentLaunchSpec) throws(AgentFailure) -> [String] {
        let conversation = try conversationArguments(spec.conversation)
        let options = try optionArguments(model: spec.model, effort: spec.effort)
        let directories = try directoryArguments(spec.extraDirectories)
        return streamArguments + ["--permission-mode", modeValue(spec.mode)] + conversation + options + directories
    }

    /// Claude's conversation and message ids are UUIDs; anything else is refused, so an id can
    /// never read as an option or a path.
    private static func conversationArguments(_ conversation: AgentLaunchSpec.Conversation) throws(AgentFailure)
        -> [String] {
        switch conversation {
        case .new(let id):
            try require(isConversationId(id), "conversation id", id)
            return ["--session-id", id]
        case .resume(let id):
            try require(isConversationId(id), "conversation id", id)
            return ["--resume", id]
        case .fork(let id, let message):
            try require(isConversationId(id), "conversation id", id)
            guard let message else { return ["--resume", id, "--fork-session"] }
            try require(isConversationId(message), "message id", message)
            return ["--resume", id, "--fork-session", "--resume-session-at", message]
        }
    }

    private static func optionArguments(model: String?, effort: String?) throws(AgentFailure) -> [String] {
        var arguments: [String] = []
        if let model {
            try require(LaunchRecord.isSafeOption(model), "model", model)
            arguments += ["--model", model]
        }
        if let effort {
            try require(LaunchRecord.isSafeOption(effort), "effort", effort)
            arguments += ["--effort", effort]
        }
        return arguments
    }

    private static func directoryArguments(_ directories: [String]) throws(AgentFailure) -> [String] {
        try require(directories.count <= maxDirectories, "folder count", String(directories.count))
        for directory in directories {
            try require(isSafePath(directory), "folder", directory)
        }
        return directories.flatMap { ["--add-dir", $0] }
    }

    /// Throws `launchFailed` naming the field and quoting the value, cleaned and bounded.
    private static func require(_ condition: Bool, _ field: String, _ value: String) throws(AgentFailure) {
        guard condition else {
            throw .launchFailed("unsafe \(field): " + TextSanitizer.plain(value, maxLength: maxQuotedBytes))
        }
    }

    private static func isConversationId(_ id: String) -> Bool {
        LaunchRecord.isSafeId(id) && UUID(uuidString: id) != nil
    }

    private static func isSafeFile(_ url: URL) -> Bool {
        url.isFileURL && isSafePath(url.path)
    }

    /// An absolute path, bounded, with no control character (Unicode category Cc), so never an
    /// option either. Format characters (Cf) are allowed: they are valid in file names.
    private static func isSafePath(_ path: String) -> Bool {
        path.hasPrefix("/") && path.utf8.count <= maxPathBytes
            && !path.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }
}

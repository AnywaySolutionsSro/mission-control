import Foundation
import MCProtocol

/// The `claude -p` stream-json launch line (spec §4.2, as amended by §13).
///
/// Every value that reaches the argument array is checked first. A launch with any value that
/// fails its check is refused whole: `arguments` returns `[]` and `transportSpec` throws. No
/// launch ever carries `--dangerously-skip-permissions`, `--allow-dangerously-skip-permissions`,
/// `--settings`, `--setting-sources` or hook events (R8): a bypass session starts with
/// `--permission-mode bypassPermissions` alone, so nothing in the stream can switch any other
/// session into bypass.
enum ClaudeLaunch {
    /// The CLI the stream-json protocol was recorded with (R10). There is no maximum.
    static let minimumVersion = AgentVersion(major: 2, minor: 1, patch: 332)

    /// At most this many `--add-dir` folders, each at most `maxDirectoryBytes`.
    static let maxDirectories = 64
    static let maxDirectoryBytes = 4_096

    /// Variables a Claude child never inherits, on top of `AgentEnvironment`'s scrub: they
    /// select an API key, another endpoint or a parent Claude's state.
    static let strippedPrefixes = ["CLAUDE", "ANTHROPIC"]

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
        guard let conversation = conversationArguments(spec.conversation),
              let options = optionArguments(model: spec.model, effort: spec.effort),
              let directories = directoryArguments(spec.extraDirectories)
        else { return [] }
        return streamArguments + ["--permission-mode", modeValue(spec.mode)] + conversation + options + directories
    }

    /// What the transport runs: the spec's executable in its working directory, with the
    /// spec's environment minus every `CLAUDE*` and `ANTHROPIC*` variable.
    static func transportSpec(_ spec: AgentLaunchSpec) throws(AgentFailure) -> TransportSpec {
        guard spec.agent == .claude else { throw .unsupported("not a Claude session") }
        let arguments = arguments(spec)
        guard !arguments.isEmpty else { throw .launchFailed("unsafe launch values") }
        let environment = spec.environment.filter { name, _ in
            !strippedPrefixes.contains { name.hasPrefix($0) }
        }
        return TransportSpec(
            executable: spec.executable, arguments: arguments, environment: environment,
            workingDirectory: spec.workingDirectory)
    }

    /// The interactive command that continues the conversation in a terminal (the hand-off,
    /// §6.9), executable first; `[]` when the id or the executable is unsafe.
    static func terminalResume(executable: String, conversationId: String, mode: PermissionMode) -> [String] {
        guard LaunchRecord.isSafeId(conversationId), isSafePath(executable) else { return [] }
        return [executable, "--resume", conversationId, "--permission-mode", modeValue(mode)]
    }

    // MARK: Parts

    /// A new conversation needs a UUID (Claude refuses anything else); every id must pass
    /// `LaunchRecord.isSafeId`, so it can never read as an option.
    private static func conversationArguments(_ conversation: AgentLaunchSpec.Conversation) -> [String]? {
        switch conversation {
        case .new(let id):
            guard LaunchRecord.isSafeId(id), UUID(uuidString: id) != nil else { return nil }
            return ["--session-id", id]
        case .resume(let id):
            guard LaunchRecord.isSafeId(id) else { return nil }
            return ["--resume", id]
        case .fork(let id, let message):
            guard LaunchRecord.isSafeId(id) else { return nil }
            guard let message else { return ["--resume", id, "--fork-session"] }
            guard LaunchRecord.isSafeId(message) else { return nil }
            return ["--resume", id, "--fork-session", "--resume-session-at", message]
        }
    }

    private static func optionArguments(model: String?, effort: String?) -> [String]? {
        var arguments: [String] = []
        if let model {
            guard LaunchRecord.isSafeOption(model) else { return nil }
            arguments += ["--model", model]
        }
        if let effort {
            guard LaunchRecord.isSafeOption(effort) else { return nil }
            arguments += ["--effort", effort]
        }
        return arguments
    }

    private static func directoryArguments(_ directories: [String]) -> [String]? {
        guard directories.count <= maxDirectories, directories.allSatisfy(isSafePath) else { return nil }
        return directories.flatMap { ["--add-dir", $0] }
    }

    /// An absolute path, bounded, with no control characters (so never an option either).
    private static func isSafePath(_ path: String) -> Bool {
        path.hasPrefix("/") && path.utf8.count <= maxDirectoryBytes
            && !path.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}

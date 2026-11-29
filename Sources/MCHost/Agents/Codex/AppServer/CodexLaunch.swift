import Foundation
import MCProtocol

/// How a Codex session's `codex app-server` is started, and the per-mode policy of spec §4.4.
///
/// The user's own Codex hooks run by default, as in their terminal. `hooksEnabled: false`
/// is the off switch: `--disable hooks` for the process and `features.hooks = false` on every
/// thread load, because Codex keeps no `config` override across a load.
enum CodexLaunch {
    /// The launch line with hooks on. Never a `CODEX_HOME`, never a bypass flag.
    static let arguments = ["app-server", "-c", "check_for_update_on_startup=false"]
    /// What is added when the session turns the user's hooks off.
    static let hooksOffArguments = ["--disable", "hooks"]
    /// Removed from the environment again, even though `AgentEnvironment` already scrubs them:
    /// another home would split the user's Codex state, and a key would bill the API.
    static let forbiddenEnvironment: Set = ["CODEX_HOME", "OPENAI_API_KEY", "CODEX_API_KEY"]

    static func transportSpec(_ spec: AgentLaunchSpec, hooksEnabled: Bool = true) -> TransportSpec {
        let arguments = hooksEnabled ? arguments : ["app-server"] + hooksOffArguments + Array(arguments.dropFirst())
        return TransportSpec(
            executable: spec.executable, arguments: arguments,
            environment: spec.environment.filter { !forbiddenEnvironment.contains($0.key) },
            workingDirectory: spec.workingDirectory)
    }

    /// The approval policy, the turn's and the thread's sandbox, and the collaboration mode.
    /// An untrusted folder is read-only and asks before everything, in every mode: a writable
    /// load there makes Codex record the folder as trusted in `~/.codex/config.toml` (spec §7.3).
    static func policy(mode: PermissionMode, folderTrusted: Bool) -> (
        approval: CodexApprovalPolicy, sandbox: CodexSandboxPolicy, threadSandbox: CodexSandboxMode,
        collaboration: CodexCollaboration
    ) {
        let collaboration: CodexCollaboration = mode == .plan ? .plan : .standard
        guard folderTrusted else { return (.onRequest, .readOnly(network: false), .readOnly, collaboration) }
        switch mode {
        case .rules, .acceptEdits: return (.onRequest, .workspaceWrite(network: false), .workspaceWrite, collaboration)
        case .plan: return (.onRequest, .readOnly(network: false), .readOnly, collaboration)
        case .bypass: return (.never, .workspaceWrite(network: false), .workspaceWrite, collaboration)
        }
    }

    /// The `config` map sent on every `thread/start` and `thread/resume`.
    static func config(effort: String?, hooksEnabled: Bool = true) -> JSONValue {
        var members: [String: JSONValue] = [:]
        if !hooksEnabled { members["features.hooks"] = .bool(false) }
        if let effort { members["model_reasoning_effort"] = .string(effort) }
        return .object(members)
    }

    /// The terminal hand-off (spec §6.9): `codex resume <thread>`. `--` keeps a thread id from
    /// ever being read as an option.
    static func terminalResume(executable: String, threadId: String) -> [String] {
        [executable, "resume", "--", threadId]
    }
}

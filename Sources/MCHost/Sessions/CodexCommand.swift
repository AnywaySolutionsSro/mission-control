import Foundation
import MCProtocol

public enum CodexCommandError: Error, Equatable, Sendable {
    case hookBinaryNotAbsolute(String)
    /// The hook path holds a control character: it cannot be written as a TOML string.
    case invalidHookBinary(String)
}

/// The command line that starts the Codex TUI in a session's tmux pane (codex-cli 0.172,
/// research codex.md §1–2).
///
/// Hooks are injected per session with `-c hooks.<Event>=[…]` and never written to the
/// user's `~/.codex/config.toml`. Codex runs a hook only once the user has trusted it, and
/// that trust is keyed on a hash of the definition, so the definitions are byte-identical
/// for every session: the stable absolute `mc-hook` path, fixed arguments and timeouts.
/// Everything per session (`MC_SESSION_ID`, `MC_HOOK_SOCKET`) travels in the environment.
enum CodexCommand {
    /// The sandbox for every mode. Inside it Codex runs commands and edits files in the
    /// project without asking; anything beyond it (a write outside the project, network)
    /// is an escalation that Codex asks about.
    static let sandbox = "workspace-write"
    /// Long enough to wait on the user, as for Claude.
    static let permissionTimeoutSeconds = 86_400
    /// The fire-and-forget events finish within a few seconds (`HookRunner`).
    static let eventTimeoutSeconds = 30

    /// `-a` per mode. Codex 0.172 has only `on-request` and `never`.
    /// - rules: `on-request`, so every escalation is a PermissionRequest our hook and rules decide.
    /// - acceptEdits: the same. The workspace-write sandbox already applies edits inside the
    ///   project without asking, which is what acceptEdits means; edits outside it and
    ///   commands that need to leave the sandbox still go through the hook.
    /// - plan: `on-request` too. The TUI has no plan flag, so here it asks as the rules do;
    ///   the structured driver sets the plan collaboration mode per turn.
    /// - bypass: `never`, so nothing asks and nothing reaches the inbox, but the sandbox stays:
    ///   an escalation fails back to the model. The research rules out
    ///   `--dangerously-bypass-approvals-and-sandbox` and does not define bypass as
    ///   `danger-full-access`, so no mode ever leaves the sandbox.
    static func approvalPolicy(for mode: PermissionMode) -> String {
        switch mode {
        case .rules, .acceptEdits, .plan: "on-request"
        case .bypass: "never"
        }
    }

    /// `(event, timeout)` in a fixed order: the trust key includes the group index.
    static let hookEvents: [(event: String, timeout: Int)] = [
        ("PermissionRequest", permissionTimeoutSeconds),
        ("PreToolUse", eventTimeoutSeconds),
        ("Stop", eventTimeoutSeconds),
        ("SessionStart", eventTimeoutSeconds),
    ]

    /// The `-c` pairs that register `mc-hook codex <Event>` for each event. They depend
    /// only on `hookBinary`, so every session passes the same bytes.
    static func hookOverrides(hookBinary: URL) throws -> [String] {
        let path = hookBinary.path
        guard path.hasPrefix("/") else { throw CodexCommandError.hookBinaryNotAbsolute(path) }
        guard !HookFields.hasControlCharacters(path) else { throw CodexCommandError.invalidHookBinary(path) }
        return hookEvents.flatMap { hook in
            // Codex runs the command through a shell, so the path is single-quoted.
            let command = ShellQuote.quote(path) + " codex " + hook.event
            return [
                "-c",
                "hooks.\(hook.event)=[{matcher=\"\",hooks=[{type=\"command\",command=\(tomlString(command)),timeout=\(hook.timeout)}]}]",
            ]
        }
    }

    /// A TOML basic string. The caller has refused control characters.
    static func tomlString(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// An argument array (never a shell string). `extra` holds the launch flags
    /// (`LaunchFlags.codex`); `--` keeps the prompt from ever being read as an option.
    static func arguments(
        codexPath: String, hookBinary: URL, projectPath: String, mode: PermissionMode, prompt: String?,
        extra: [String] = []
    ) throws -> [String] {
        // `--no-alt-screen`: Codex writes into the pane's history, which the wheel scrolls
        // (`TmuxLockdown`); in the alternate screen there is no history at all.
        [codexPath, "--cd", projectPath, "--sandbox", sandbox, "--ask-for-approval", approvalPolicy(for: mode), "--no-alt-screen"]
            + (try hookOverrides(hookBinary: hookBinary))
            + extra
            + (prompt.map { ["--", $0] } ?? [])
    }
}

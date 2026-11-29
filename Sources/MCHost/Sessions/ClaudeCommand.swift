import Foundation
import MCProtocol

/// The command line that starts Claude Code in a session's tmux pane.
enum ClaudeCommand {
    /// Claude Code's `--permission-mode` value for each of our modes. `default` keeps
    /// Claude's own prompts, which our PermissionRequest hook answers through the rules.
    static func permissionModeValue(for mode: PermissionMode) -> String {
        switch mode {
        case .rules: "default"
        case .acceptEdits: "acceptEdits"
        case .plan: "plan"
        case .bypass: "bypassPermissions"
        }
    }

    /// Environment for Claude Code itself. Claude Code 2.1.332 no longer offers TodoWrite even
    /// with this set: the plan comes from its TaskCreate/TaskUpdate calls (live check V1).
    /// Kept for older versions, which need it for TodoWrite; it is harmless otherwise.
    static let environment = ["CLAUDE_CODE_ENABLE_TODO_TOOLS": "1"]

    /// An argument array (never a shell string). `--session-id` makes Claude's own session
    /// id (and so its transcript's name) ours, a lowercased UUID; `extra` holds the launch
    /// flags (`LaunchFlags.claude`); `--` keeps the prompt from ever being read as an option.
    static func arguments(
        claudePath: String, sessionId: String, settings: URL, mode: PermissionMode, prompt: String?,
        extra: [String] = []
    ) -> [String] {
        [
            claudePath, "--settings", settings.path, "--permission-mode", permissionModeValue(for: mode),
            "--session-id", sessionId,
        ] + extra + (prompt.map { ["--", $0] } ?? [])
    }
}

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
        case .bypass: "bypassPermissions"
        }
    }

    /// An argument array (never a shell string). `--` keeps the prompt from ever being
    /// read as an option.
    static func arguments(claudePath: String, settings: URL, mode: PermissionMode, prompt: String?) -> [String] {
        [claudePath, "--settings", settings.path, "--permission-mode", permissionModeValue(for: mode)]
            + (prompt.map { ["--", $0] } ?? [])
    }
}

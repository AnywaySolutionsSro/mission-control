import Foundation
import MCProtocol

/// The flags that carry a session's model and effort, and the resume command lines
/// (research lifecycle.md §4, §6, §7.3). Only validated `LaunchChoice` values reach them.
/// Model and effort always travel as flags of this one process, never as environment
/// variables or edits of the user's own settings.
enum LaunchFlags {
    /// Every Codex launch: no blocking update dialog. The host owns update checks.
    static let codexNoUpdateCheck = ["-c", "check_for_update_on_startup=false"]

    /// `--model <m> --effort <e>`, each only when set.
    static func claude(_ choice: LaunchChoice) -> [String] {
        (choice.model.map { ["--model", $0] } ?? []) + (choice.effort.map { ["--effort", $0] } ?? [])
    }

    /// `-m <slug> -c model_reasoning_effort="<e>"`, each only when set, then the update
    /// check override.
    static func codex(_ choice: LaunchChoice) -> [String] {
        (choice.model.map { ["-m", $0] } ?? [])
            + (choice.effort.map { ["-c", "model_reasoning_effort=\"\($0)\""] } ?? [])
            + codexNoUpdateCheck
    }

    /// `claude --resume <id> --settings <file> --permission-mode <m> [--model] [--effort]`.
    /// Resume restores the model and mode but not `--settings`, so every flag is repeated.
    /// No `--session-id`: Claude refuses it together with `--resume`.
    static func claudeResume(
        claudePath: String, conversationId: String, settings: URL, mode: PermissionMode, choice: LaunchChoice
    ) -> [String] {
        [
            claudePath, "--resume", conversationId, "--settings", settings.path,
            "--permission-mode", ClaudeCommand.permissionModeValue(for: mode),
        ] + claude(choice)
    }

    /// `codex resume <thread id>` followed by the session's own launch flags (sandbox,
    /// approvals, hooks), then the model, effort and update override. `launch` is the
    /// session's launch command without a prompt, executable first.
    static func codexResume(launch: [String], threadId: String, choice: LaunchChoice) -> [String] {
        guard let executable = launch.first else { return [] }
        return [executable, "resume", threadId] + launch.dropFirst() + codex(choice)
    }

    /// A conversation id as the agents write it: a UUID, lowercased.
    static func conversationId(_ raw: String) -> String? {
        guard raw.utf8.count == 36, let uuid = UUID(uuidString: raw) else { return nil }
        return uuid.uuidString.lowercased()
    }
}

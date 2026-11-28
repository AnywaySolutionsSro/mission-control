import Foundation
import MCProtocol

/// Why a session cannot be resumed; `message` is safe to show.
public enum ResumeError: Error, Equatable, Sendable {
    /// The host never learnt the agent's conversation id.
    case noConversation
    /// The stored launch is not something the host would ever run.
    case invalidLaunch
    /// An agent this host cannot resume.
    case unsupportedAgent

    public var message: String {
        switch self {
        case .noConversation: "no conversation to resume"
        case .invalidLaunch: "the session’s launch settings are invalid"
        case .unsupportedAgent: "this agent cannot be resumed"
        }
    }
}

/// The command line that brings a conversation back in a new tmux pane: the same agent,
/// conversation, permission mode, model and effort, and every launch flag the agent does
/// not keep by itself. An argument array, never a shell string. It never carries a prompt.
enum ResumeCommand {
    /// Codex resolves through the session's `PATH` (the login shell's), as typed in a shell.
    static let env = "/usr/bin/env"

    static func arguments(
        for launch: LaunchRecord, mode: PermissionMode, claudePath: String, settings: URL
    ) throws(ResumeError) -> [String] {
        guard let conversation = launch.conversationId else { throw .noConversation }
        guard LaunchRecord.isSafeId(conversation),
              [launch.model, launch.effort].allSatisfy({ $0.map(LaunchRecord.isSafeOption) ?? true }),
              LaunchRecord.areSafeArguments(launch.extraArguments)
        else { throw .invalidLaunch }
        switch launch.agent {
        case .claude:
            return claude(launch, conversation: conversation, mode: mode, claudePath: claudePath, settings: settings)
        case .codex:
            return codex(launch, conversation: conversation, mode: mode)
        case .unknown:
            throw .unsupportedAgent
        }
    }

    /// `--resume` keeps the id and transcript but not `--settings` (our hooks), so they are
    /// passed again with the mode, model and effort (research/lifecycle.md §4.1).
    static func claude(_ launch: LaunchRecord, conversation: String, mode: PermissionMode, claudePath: String, settings: URL) -> [String] {
        // The one Claude resume command line, the lifecycle's (`LaunchFlags.claudeResume`).
        LaunchFlags.claudeResume(
            claudePath: claudePath, conversationId: conversation, settings: settings, mode: mode,
            choice: LaunchChoice(model: launch.model, effort: launch.effort)
        ) + launch.extraArguments
    }

    /// `-c` overrides are per process, so hooks, sandbox, approval, model and effort are all
    /// passed again; the update check stays off so no dialog blocks the resume (§4.2).
    static func codex(_ launch: LaunchRecord, conversation: String, mode: PermissionMode) -> [String] {
        [env, "codex", "resume", conversation, "-c", "check_for_update_on_startup=false"]
            + launch.extraArguments
            + ["--sandbox", "workspace-write", "--ask-for-approval", codexApproval(for: mode)]
            + (launch.model.map { ["-m", $0] } ?? [])
            + (launch.effort.map { ["-c", "model_reasoning_effort=" + $0] } ?? [])
    }

    /// Codex has no "accept edits" mode: the workspace sandbox already lets it edit, so only
    /// bypass stops it asking. Never the sandbox bypass.
    static func codexApproval(for mode: PermissionMode) -> String {
        mode == .bypass ? "never" : "on-request"
    }
}

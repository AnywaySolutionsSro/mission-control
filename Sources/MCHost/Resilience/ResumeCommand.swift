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
    /// The session's agent is not installed on this host (any more).
    case agentMissing

    public var message: String {
        switch self {
        case .noConversation: "no conversation to resume"
        case .invalidLaunch: "the session’s launch settings are invalid"
        case .unsupportedAgent: "this agent cannot be resumed"
        case .agentMissing: "the session’s agent is not installed"
        }
    }
}

/// The command line that brings a conversation back in a new tmux pane: the same agent,
/// conversation, permission mode, model and effort, and every launch flag the agent does
/// not keep by itself. An argument array, never a shell string. It never carries a prompt.
enum ResumeCommand {
    /// Where the agents are and what their hooks run, as the host knows them.
    struct Tools {
        let claudePath: String
        /// Nil while no `codex` executable was found.
        let codexPath: String?
        let hookBinary: URL
    }

    /// `settings` is the session's Claude settings file (written again if it went missing);
    /// only a Claude resume asks for it.
    static func arguments(
        for launch: LaunchRecord, mode: PermissionMode, tools: Tools, settings: () throws -> URL
    ) throws -> [String] {
        guard let conversation = launch.conversationId else { throw ResumeError.noConversation }
        guard LaunchRecord.isSafeId(conversation),
              [launch.model, launch.effort].allSatisfy({ $0.map(LaunchRecord.isSafeOption) ?? true }),
              LaunchRecord.areSafeArguments(launch.extraArguments)
        else { throw ResumeError.invalidLaunch }
        switch launch.agent {
        case .claude:
            return claude(
                launch, conversation: conversation, mode: mode, claudePath: tools.claudePath, settings: try settings())
        case .codex:
            guard let codexPath = tools.codexPath else { throw ResumeError.agentMissing }
            return try codex(launch, conversation: conversation, mode: mode, codexPath: codexPath, hookBinary: tools.hookBinary)
        case .unknown:
            throw ResumeError.unsupportedAgent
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

    /// `-c` overrides are per process, so the session's own launch command line (sandbox,
    /// approvals, hooks: `CodexCommand`, in the folder it ran in) is passed again after
    /// `resume <thread>`, then the model, the effort and the update check kept off so no
    /// dialog blocks the resume (`LaunchFlags.codexResume`, §4.2).
    static func codex(
        _ launch: LaunchRecord, conversation: String, mode: PermissionMode, codexPath: String, hookBinary: URL
    ) throws -> [String] {
        let command = try CodexCommand.arguments(
            codexPath: codexPath, hookBinary: hookBinary, projectPath: launch.workingDirectory, mode: mode, prompt: nil)
        return LaunchFlags.codexResume(
            launch: command, threadId: conversation, choice: LaunchChoice(model: launch.model, effort: launch.effort)
        ) + launch.extraArguments
    }
}

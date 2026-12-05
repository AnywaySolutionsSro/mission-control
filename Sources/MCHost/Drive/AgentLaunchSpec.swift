import Foundation
import MCProtocol

/// Everything a driver needs to start one session's agent.
public struct AgentLaunchSpec: Sendable, Equatable {
    public enum Conversation: Sendable, Equatable {
        /// A new conversation with the id the host chose.
        case new(id: String)
        case resume(id: String)
        /// A copy of conversation `id`, cut after item `at` (`nil`: all of it).
        case fork(id: String, at: String?)
    }

    public let sessionId: String
    public let agent: AgentKind
    public let executable: URL
    public let workingDirectory: URL
    public let conversation: Conversation
    public let mode: PermissionMode
    public let model: String?
    public let effort: String?
    public let extraDirectories: [String]
    /// Whether the agent trusts the folder (Codex). An untrusted folder is only ever read.
    public let folderTrusted: Bool
    /// Already scrubbed of API keys and of the app's own variables.
    public let environment: [String: String]
    /// The root of the Git repository the session works in (its project, also when it runs
    /// in a worktree of it); `nil` outside a repository. For a driver that looks trust up by
    /// repository. No driver reads it yet.
    public let gitRoot: URL?
    /// Codex only: the last policy the session said app-server runs with
    /// (`AgentEvent.policy`), as the host stored it. A restore uses it when the journal no
    /// longer says. Nil when the host has none: the policy is then not known.
    public let lastAppliedPolicy: CodexPolicy?
    /// The host's own folder for this session's composer uploads (`AttachmentService`): an
    /// image a message names by its absolute path is read only from here. Nil: none.
    public let uploadFolder: URL?

    public init(
        sessionId: String, agent: AgentKind, executable: URL, workingDirectory: URL, conversation: Conversation,
        mode: PermissionMode, model: String?, effort: String?, extraDirectories: [String], folderTrusted: Bool,
        environment: [String: String], gitRoot: URL? = nil, lastAppliedPolicy: CodexPolicy? = nil, uploadFolder: URL? = nil
    ) {
        self.uploadFolder = uploadFolder
        self.gitRoot = gitRoot
        self.lastAppliedPolicy = lastAppliedPolicy
        self.sessionId = sessionId
        self.agent = agent
        self.executable = executable
        self.workingDirectory = workingDirectory
        self.conversation = conversation
        self.mode = mode
        self.model = model
        self.effort = effort
        self.extraDirectories = extraDirectories
        self.folderTrusted = folderTrusted
        self.environment = environment
    }
}

/// Why a driver could not do what it was asked. The associated text is for the log and for
/// tests; it may quote the agent, so it never reaches a client. `message` does.
public enum AgentFailure: Error, Equatable, Sendable {
    case notRunning, launchFailed(String), handshakeFailed(String), timedOut(String), refused(String)
    case unsupported(String), apiKeyInUse, versionUnsupported(found: String, supported: String)

    /// The supported version is Octopod's own text; it is still cleaned and cut to this.
    static let maxVersionLength = 64

    /// The failure as a word for the log: its kind, or the code it carries. Codes are the
    /// host's own fixed words, never an agent's text.
    var logWord: String {
        switch self {
        case .notRunning: "not running"
        case .launchFailed: "launch failed"
        case .handshakeFailed(let step): step
        case .timedOut: "timed out"
        case .refused(let code): code
        case .unsupported: "unsupported"
        case .apiKeyInUse: "api key in use"
        case .versionUnsupported: "version unsupported"
        }
    }

    /// What the user reads: fixed words, never the agent's.
    public var message: String {
        switch self {
        case .notRunning: "The agent is not running."
        case .launchFailed: "The agent could not be started."
        case .handshakeFailed: "The agent did not complete its handshake."
        case .timedOut: "The agent did not answer in time."
        case .refused(HostEngine.lingeringCheckingCode): HostEngine.lingeringChecking
        case .refused(HostEngine.collectingCode): HostEngine.collectingMessage
        case .refused(let code) where code.hasPrefix(HostEngine.lingeringCodePrefix):
            HostEngine.lingeringText(String(code.dropFirst(HostEngine.lingeringCodePrefix.count)))
        case .refused: "The agent refused the request."
        case .unsupported: "This agent cannot do that."
        case .apiKeyInUse: "This session would bill an API key, so it was stopped."
        case .versionUnsupported(_, let supported):
            "This version of the agent is not supported. Octopod supports "
                + TextSanitizer.plain(supported, maxLength: Self.maxVersionLength) + "."
        }
    }
}

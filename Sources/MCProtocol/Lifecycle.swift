import Foundation

/// One model an agent can run, with the reasoning efforts it accepts.
public struct AgentModelOption: Codable, Sendable, Hashable {
    /// What the host passes to the CLI (`opus`, `claude-opus-5-5`, `gpt-6.2-sol`).
    public let id: String
    public let label: String
    /// Effort levels for this model, lowest first.
    public let efforts: [String]
    public let defaultEffort: String?

    public init(id: String, label: String, efforts: [String], defaultEffort: String?) {
        self.id = id
        self.label = label
        self.efforts = efforts
        self.defaultEffort = defaultEffort
    }
}

/// What the host knows about one coding agent CLI (`ServerMessage.agentInventory`).
/// Never carries an account's email, organisation or tokens.
public struct AgentStatus: Codable, Sendable, Hashable {
    public let agent: AgentKind
    /// An executable was found.
    public let installed: Bool
    /// It answered `--version`, and Octopod supports that version (Codex: one minor).
    public let usable: Bool
    /// Why an installed agent is not usable, in words for the user ("Octopod supports Codex
    /// 0.172; this Mac has 0.180.0"). Nil when it is usable, and from a host that predates it.
    public let unusableReason: String?
    public let path: String?
    public let version: String?
    /// `nil` while unknown (not checked yet, or the check failed).
    public let loggedIn: Bool?
    /// When a Claude subscription sign-in ends; `nil` when unknown or not applicable.
    public let loginExpiresAt: Date?
    /// `nil` while unknown. Claude installs updates itself: its sessions report
    /// `SessionLifecycleState.restartAvailable` instead.
    public let updateAvailable: Bool?
    public let latestVersion: String?
    /// The models a session can be started with or switched to.
    public let models: [AgentModelOption]
    /// The host's defaults for new sessions of this agent (Settings).
    public let defaultModel: String?
    public let defaultEffort: String?
    /// The agent New Session preselects.
    public let isDefault: Bool

    public init(
        agent: AgentKind, installed: Bool, usable: Bool, path: String?, version: String?,
        loggedIn: Bool?, loginExpiresAt: Date?, updateAvailable: Bool?, latestVersion: String?,
        models: [AgentModelOption], defaultModel: String?, defaultEffort: String?, isDefault: Bool,
        unusableReason: String? = nil
    ) {
        self.unusableReason = unusableReason
        self.agent = agent
        self.installed = installed
        self.usable = usable
        self.path = path
        self.version = version
        self.loggedIn = loggedIn
        self.loginExpiresAt = loginExpiresAt
        self.updateAvailable = updateAvailable
        self.latestVersion = latestVersion
        self.models = models
        self.defaultModel = defaultModel
        self.defaultEffort = defaultEffort
        self.isDefault = isDefault
    }
}

/// A saved conversation that can be resumed (`ServerMessage.conversations`). Only the
/// first prompt is ever read from it, cut short.
public struct ConversationSummary: Codable, Sendable, Hashable, Identifiable {
    /// The agent's conversation id (Claude session id, Codex thread id), a lowercase UUID.
    public let id: String
    public let agent: AgentKind
    public let firstPrompt: String?
    public let modifiedAt: Date

    public init(id: String, agent: AgentKind, firstPrompt: String?, modifiedAt: Date) {
        self.id = id
        self.agent = agent
        self.firstPrompt = firstPrompt
        self.modifiedAt = modifiedAt
    }
}

/// A session's lifecycle state (`ServerMessage.sessionLifecycle`), sent on subscribe and
/// whenever it changes.
public struct SessionLifecycleState: Codable, Sendable, Hashable {
    public let sessionId: String
    /// The agent reported that its sign-in ended: `beginLogin` fixes it for every session.
    public let needsLogin: Bool
    /// The model and effort the host last set (at launch or by `setSessionModel`); `nil`
    /// means the agent's own default.
    public let model: String?
    public let effort: String?
    /// The session runs an older build than the one installed: a restart applies it.
    public let restartAvailable: Bool
    /// A restart, resume or model change of this session is in progress.
    public let busy: Bool
    /// Why the session is paused: its broker cannot keep its record, so it reads the agent
    /// no more until it can. Nil while it runs; absent from an older host.
    public let paused: SessionPause?
    /// The session's agent crashed, and no agent has run for it since. False from an older
    /// host, which does not say.
    public let crashed: Bool

    public init(
        sessionId: String, needsLogin: Bool, model: String?, effort: String?, restartAvailable: Bool, busy: Bool,
        paused: SessionPause? = nil, crashed: Bool = false
    ) {
        self.sessionId = sessionId
        self.needsLogin = needsLogin
        self.model = model
        self.effort = effort
        self.restartAvailable = restartAvailable
        self.busy = busy
        self.paused = paused
        self.crashed = crashed
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId, needsLogin, model, effort, restartAvailable, busy, paused, crashed
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            sessionId: try values.decode(String.self, forKey: .sessionId),
            needsLogin: try values.decode(Bool.self, forKey: .needsLogin),
            model: try values.decodeIfPresent(String.self, forKey: .model),
            effort: try values.decodeIfPresent(String.self, forKey: .effort),
            restartAvailable: try values.decode(Bool.self, forKey: .restartAvailable),
            busy: try values.decode(Bool.self, forKey: .busy),
            paused: try values.decodeIfPresent(SessionPause.self, forKey: .paused),
            crashed: try values.decodeIfPresent(Bool.self, forKey: .crashed) ?? false)
    }
}

/// Why a session is paused (`SessionLifecycleState.paused`).
public enum SessionPause: String, Codable, Sendable, Hashable {
    /// The Studio's disk is full.
    case diskFull
    /// The broker named a reason this version does not know, or a newer host sent one.
    case unknown

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// Progress of `updateAgent`.
public enum AgentUpdatePhase: String, Codable, Sendable {
    case started, succeeded, failed
    /// A phase from a newer host; shown neutrally.
    case unknown

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

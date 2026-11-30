import Foundation
import MCProtocol

/// The handshake is done.
public struct AgentReady: Sendable, Equatable {
    public let conversationId: String
    public let model: String?
    public let mode: PermissionMode
    public let cliVersion: String?
    /// The subscription's kind (`max`, `chatgpt`): never an email, an organisation or a token.
    public let subscription: String?

    public init(conversationId: String, model: String?, mode: PermissionMode, cliVersion: String?, subscription: String?) {
        self.conversationId = conversationId
        self.model = model
        self.mode = mode
        self.cliVersion = cliVersion
        self.subscription = subscription
    }
}

public struct TurnEnd: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        /// The text is the agent's: untrusted.
        case completed, interrupted, failed(FailureKind, String)
    }

    public enum FailureKind: String, Sendable {
        case auth, usageLimit, context, other
    }

    public let outcome: Outcome
    /// The agent began the turn by itself (a background task finished), not the user.
    public let startedByAgent: Bool

    public init(outcome: Outcome, startedByAgent: Bool) {
        self.outcome = outcome
        self.startedByAgent = startedByAgent
    }
}

public struct SessionMetrics: Sendable, Equatable {
    public let model: String?
    /// 0...100.
    public let contextUsedPercent: Double?
    /// A list-price estimate on a subscription.
    public let costUSD: Double?

    public init(model: String?, contextUsedPercent: Double?, costUSD: Double?) {
        self.model = model
        self.contextUsedPercent = contextUsedPercent
        self.costUSD = costUSD
    }
}

/// The subscription's usage windows as the agent last reported them.
public struct AgentLimits: Sendable, Equatable {
    public let windows: [UsageWindow]
    /// A window is used up: the agent refuses turns until it resets.
    public let rejected: Bool
    /// Claude only: a window is used up and the account goes on on extra usage.
    public let usingOverage: Bool
    public let observedAt: Date

    public init(windows: [UsageWindow], rejected: Bool, usingOverage: Bool = false, observedAt: Date) {
        self.windows = windows
        self.rejected = rejected
        self.usingOverage = usingOverage
        self.observedAt = observedAt
    }
}

public enum AgentNotice: Sendable, Equatable {
    case authRequired, compacting, compacted(String?), modelRerouted(String), warning(String), oversizedLine(Int)
    /// What the broker said of its journal, for the user: the session is paused for this
    /// reason, or (nil) it runs. Told after every report of the broker's, changed or not.
    case paused(SessionPause?)
}

extension SessionPause {
    /// What a broker's degradation means to the user. A journal that is full
    /// (`journalFull`) is the driver's to cut, at once: it pauses nothing the user would
    /// see. A broker reports one reason at a time, so `journalFull` also ends a pause for
    /// `diskFull` or `unknown`.
    init?(_ degradation: BrokerDegradation?) {
        switch degradation {
        case .diskFull?: self = .diskFull
        case .unknown?: self = .unknown
        case .journalFull?, nil: return nil
        }
    }
}

/// Everything a driver tells the engine, in order. Both drivers speak only this.
public enum AgentEvent: Sendable, Equatable {
    case ready(AgentReady), catalog(SessionCatalog)
    case turnStarted(id: String?), turnEnded(TurnEnd)
    /// A new item, or a replacement for the item with the same id.
    case item(TimelineItem), textDelta(itemId: String, text: String)
    case approval(ApprovalRequest), approvalCancelled(AgentRequestID)
    case inputState(clientId: UUID, InputState)
    case metrics(SessionMetrics), limits(AgentLimits)
    /// The full set each time (a level, not an edge).
    case background([BackgroundTaskInfo]), mcp([McpServerInfo])
    /// `exited` is always the last event.
    case notice(AgentNotice), exited(AgentExit)
    /// Codex only: what app-server was last told to run with changed; nil when it is not
    /// known. The host stores it and hands it back in `AgentLaunchSpec.lastAppliedPolicy`.
    case policy(CodexPolicy?)
}

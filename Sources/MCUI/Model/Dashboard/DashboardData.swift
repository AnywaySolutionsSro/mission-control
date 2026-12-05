import Foundation
import MCProtocol

/// The Claude subscription's limits as the latest worker status line reported them.
/// The status line has no per-model window, so `fable` stays nil until a source has one.
public struct ClaudeUsage: Equatable, Sendable {
    public var weekly: UsageWindow?
    public var fable: UsageWindow?
    /// Gone for verified Ultra accounts; shown only when reported.
    public var fiveHour: UsageWindow?

    public init(weekly: UsageWindow? = nil, fable: UsageWindow? = nil, fiveHour: UsageWindow? = nil) {
        self.weekly = weekly
        self.fable = fable
        self.fiveHour = fiveHour
    }
}

/// One session's own usage, when the host reports it.
public struct SessionUsage: Equatable, Sendable {
    public let contextPercent: Double?
    /// A list-price estimate, not a bill, for a subscription session.
    public let costUSD: Double?

    public init(contextPercent: Double?, costUSD: Double?) {
        self.contextPercent = HealthBounds.percent(contextPercent)
        self.costUSD = costUSD.flatMap { $0.isFinite && $0 >= 0 ? min($0, 1_000_000) : nil }
    }
}

/// Everything the dashboard draws, as it arrived from the host.
public struct DashboardData: Equatable, Sendable {
    public var health: StudioHealth?
    public var claude = ClaudeUsage()
    public var budget: SupervisorBudget?
    /// Each agent's windows as the host last sent them (`ServerMessage.agentUsage`), from a
    /// host that announces `HostFeature.agentUsage`. When an agent has none here, Claude's
    /// come from `claude` and Codex's from the health sample (an older host).
    public var agentUsage: [AgentKind: AgentUsage] = [:]
    /// By session id.
    public var sessionUsage: [String: SessionUsage] = [:]

    public init() {}
}

/// How a value reads: normal (accent), warning (amber) or critical (red), or nothing to show.
public enum UsageLevel: Int, Comparable, Sendable, CaseIterable {
    case unavailable, normal, warning, critical

    public static func < (a: UsageLevel, b: UsageLevel) -> Bool { a.rawValue < b.rawValue }

    /// Amber at `warning` or more, red at `critical` or more.
    static func of(_ value: Double?, warning: Double, critical: Double) -> UsageLevel {
        guard let value else { return .unavailable }
        if value >= critical { return .critical }
        return value >= warning ? .warning : .normal
    }
}

/// The thresholds the dashboard colours by.
enum Thresholds {
    /// A usage window or budget: amber at 70 %, red at 90 %.
    static let usage = (warning: 70.0, critical: 90.0)
    static let cpu = (warning: 70.0, critical: 90.0)
    /// Disk used (of the home volume).
    static let disk = (warning: 85.0, critical: 95.0)
    /// A session's context window.
    static let context = (warning: 85.0, critical: 95.0)
    /// One session's summed %CPU: more than one and a half busy cores looks like a runaway.
    static let sessionCPU = (warning: 150.0, critical: 400.0)
    static let sessionRSS: (warning: UInt64, critical: UInt64) = (8 << 30, 24 << 30)
    /// A session's pane running longer than this is "long-running".
    static let longRunning: TimeInterval = 24 * 3_600
    /// A health sample older than this is shown as stale (samples come every 10 s).
    static let healthStaleAfter: TimeInterval = 60

    static func memory(_ pressure: MemoryPressure) -> UsageLevel {
        switch pressure {
        case .normal: .normal
        case .warning: .warning
        case .critical: .critical
        case .unknown: .unavailable
        }
    }

    static func thermal(_ level: ThermalLevel) -> UsageLevel {
        switch level {
        case .nominal, .fair: .normal
        case .serious: .warning
        case .critical: .critical
        case .unknown: .unavailable
        }
    }
}

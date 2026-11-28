import Foundation

/// What a supervisor run does, and the fixed limits each kind runs under.
public enum SupervisorRunKind: String, Codable, Sendable, CaseIterable {
    case summary, ideas, chat

    /// The models the supervisor may use. Never Fable or Opus: those limits are the user's.
    static let allowedModels: Set<String> = ["claude-haiku-5-5", "claude-sonnet-5-5"]

    var model: String {
        switch self {
        case .summary: "claude-haiku-5-5"
        case .ideas, .chat: "claude-sonnet-5-5"
        }
    }

    /// `max_tokens` of every request in the run.
    var maxTokens: Int {
        switch self {
        case .summary: 2048
        case .ideas: 4096
        case .chat: 2048
        }
    }

    /// The most one run may spend (estimated, margin included): no request starts that
    /// could take the run past it.
    var runCapUSD: Double {
        switch self {
        case .summary: 0.25
        case .ideas: 1.00
        case .chat: 0.50
        }
    }

    /// Requests per run, tool rounds included. The last one may not call read tools.
    static let maxRequests = 8
}

/// Why a run happens: the user asked (on demand), or a schedule fired. Past the budget's
/// warning threshold only on-demand runs are admitted.
public enum SupervisorRunOrigin: String, Codable, Sendable {
    case onDemand, scheduled
}

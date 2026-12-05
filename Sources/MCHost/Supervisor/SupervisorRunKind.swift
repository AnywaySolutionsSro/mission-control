import Foundation
import MCProtocol

/// What a supervisor run does, and the fixed limits each kind runs under.
public enum SupervisorRunKind: String, Codable, Sendable, CaseIterable {
    case summary, ideas, chat
    /// The supervisor panel's "Doctor" mode: a diagnosis of the agents' setup, which needs more
    /// reads, longer answers and a higher cap than a chat (spec §15.1, ruling R19).
    case doctor
    /// A daily or weekly briefing: what finished, what waits and what is next, for the feed
    /// (assistant spec §5.4). The initiative tick starts one when it is due (`briefingTick`).
    case briefing

    /// The models the supervisor may use. Never Fable or Opus: those limits are the user's.
    static let allowedModels: Set<String> = ["claude-haiku-5-5", "claude-sonnet-5-5"]

    /// The kinds about one project's own work: every kind but the doctor. Tools that read a
    /// project's tree or its git name these, so the doctor is not offered them.
    static let projectKinds: Set<SupervisorRunKind> = [.summary, .ideas, .chat]

    var model: String {
        switch self {
        case .summary: "claude-haiku-5-5"
        case .ideas, .chat, .doctor, .briefing: "claude-sonnet-5-5"
        }
    }

    /// `max_tokens` of every request in the run.
    var maxTokens: Int {
        switch self {
        case .summary: 2048
        case .ideas, .doctor: 4096
        case .chat, .briefing: 2048
        }
    }

    /// The most one run may spend (estimated, margin included): no request starts that
    /// could take the run past it.
    var runCapUSD: Double {
        switch self {
        case .summary: 0.25
        case .ideas: 1.00
        case .chat: 0.50
        case .doctor: SupervisorContext.doctorRunCapUSD
        case .briefing: 0.50
        }
    }

    /// The model of a run of this kind and origin: a scheduled ideas run uses Haiku (spec
    /// §17.2, ruling R39); every other run uses `model`.
    func model(_ origin: SupervisorRunOrigin) -> String {
        self == .ideas && origin == .scheduled ? "claude-haiku-5-5" : model
    }

    /// The cap of a run of this kind and origin: $0.30 for a scheduled ideas run (spec §17.2)
    /// and for a wake (`event`, at most 24 a day, so at most $7.20 a day); `runCapUSD` for every other.
    func runCapUSD(_ origin: SupervisorRunOrigin) -> Double {
        (self == .ideas && origin == .scheduled) || origin == .event ? Self.unattendedCapUSD : runCapUSD
    }

    /// The cap of a scheduled ideas run and of a wake.
    static let unattendedCapUSD = 0.30

    /// Requests per run, tool rounds included. The last one may not call read tools.
    var maxRequests: Int {
        switch self {
        case .summary, .ideas, .chat, .briefing: 8
        case .doctor: 16
        }
    }
}

/// Why a run happens: the user asked (on demand), a schedule fired, or the host started it
/// after something happened (an event, such as a followed session finishing). Past the
/// budget's warning threshold only on-demand runs are admitted. The only event runs are wakes
/// (`SupervisorService+Events`).
public enum SupervisorRunOrigin: String, Codable, Sendable, CaseIterable {
    case onDemand, scheduled, event

    /// Whether the user asked for the run. Only such a run is admitted past the warning threshold.
    var isAttended: Bool {
        switch self {
        case .onDemand: true
        case .scheduled, .event: false
        }
    }
}

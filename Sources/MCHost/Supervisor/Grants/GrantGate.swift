import Foundation
import MCProtocol

/// When each grant was used, as the host recorded it (`GrantStore.usage(now:)`). The gate
/// counts these against a grant's hourly rate.
struct GrantUsage: Sendable, Equatable {
    /// The window a `messageOwnSessions` rate counts over: one hour.
    static let rateWindowSeconds: TimeInterval = 3_600

    let useTimes: [UUID: [Date]]

    init(useTimes: [UUID: [Date]]) {
        self.useTimes = useTimes
    }

    /// The grant's uses later than one hour before `now`. A use dated after `now` counts too,
    /// so a clock that went back never frees a use.
    func usesInLastHour(of grantId: UUID, now: Date) -> Int {
        let start = now.addingTimeInterval(-Self.rateWindowSeconds)
        return (useTimes[grantId] ?? []).count { $0 > start }
    }
}

/// The Supervisor's budget as the gate sees it. Only `active` lets a grant act.
enum BudgetView: Sendable, Equatable {
    case active
    case limited
    case stopped

    /// `notConfigured` reads as `stopped`.
    init(_ state: SupervisorBudget.State) {
        switch state {
        case .active: self = .active
        case .limited: self = .limited
        case .stopped, .notConfigured: self = .stopped
        }
    }
}

extension SupervisorGrant {
    /// Given by `now`, not yet expired (`now` before `expiresAt`) and never revoked. The gate
    /// and `GrantStore.recordUse` both decide liveness with this.
    func isLive(at now: Date) -> Bool {
        revokedAt == nil && createdAt <= now && now < expiresAt
    }
}

/// Decides whether a proposal the brain made is carried out under a standing grant the user
/// gave, or stays a card. Pure: it reads only its arguments.
///
/// Only three actions can ever be performed, each by one scope:
/// - `.startBrief` by `startSessions`: the brief's mode is one of the grant's modes, it runs
///   in a worktree when the grant says `worktreeOnly`, and the grant's `uses` are under `max`.
/// - `.replyToSession` by `messageOwnSessions`: to a session in `ownSessions`, with fewer
///   uses in the last hour than `maxPerHour`.
/// - `.sessionControl` by `controlOwnSessions`: `interrupt` or `compact`, of a session in
///   `ownSessions`.
///
/// Every other action, a batch of briefs included, is a card. So is everything while grants
/// are not `enabled`, while the budget is not `active`, or for no project. A grant covers an
/// action only in its own project, from `createdAt` until before `expiresAt`, and never once
/// it has a `revokedAt`.
enum GrantGate {
    enum Verdict: Equatable, Sendable {
        case card
        case perform(grantId: UUID)
    }

    static func evaluate(
        _ action: ThreadAction, project: String?, ownSessions: Set<String>, grants: [SupervisorGrant],
        usage: GrantUsage, budget: BudgetView, enabled: Bool, now: Date
    ) -> Verdict {
        guard enabled, budget == .active, let project else { return .card }
        let live = grants.filter { isLive($0, project: project, now: now) }
        let covering = live.filter { covers($0, action, ownSessions: ownSessions, usage: usage, now: now) }
        let first = covering.min { ($0.expiresAt, $0.id.uuidString) < ($1.expiresAt, $1.id.uuidString) }
        return first.map { .perform(grantId: $0.id) } ?? .card
    }

    /// Given for this project, already given, not yet expired and never revoked.
    private static func isLive(_ grant: SupervisorGrant, project: String, now: Date) -> Bool {
        grant.projectPath == project && grant.isLive(at: now)
    }

    private static func covers(
        _ grant: SupervisorGrant, _ action: ThreadAction, ownSessions: Set<String>, usage: GrantUsage, now: Date
    ) -> Bool {
        switch (action, grant.scope) {
        case (.startBrief(let brief), .startSessions(let max, let modes, let worktreeOnly)):
            return grant.uses < max && modes.contains(brief.mode) && SessionBrief.allowedModes.contains(brief.mode)
                && (!worktreeOnly || brief.isolation == .worktree)
        case (.replyToSession(let sessionId, _), .messageOwnSessions(let maxPerHour)):
            return ownSessions.contains(sessionId) && usage.usesInLastHour(of: grant.id, now: now) < maxPerHour
        case (.sessionControl(let sessionId, let control, _), .controlOwnSessions):
            return ownSessions.contains(sessionId) && isGrantable(control)
        default:
            return false
        }
    }

    /// Interrupting and compacting only: a model change, stopping a task or a resume stays a card.
    private static func isGrantable(_ control: SessionControl) -> Bool {
        switch control {
        case .interrupt, .compact: true
        case .setModel, .stopTask, .resume: false
        }
    }
}

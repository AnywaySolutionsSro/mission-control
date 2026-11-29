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

/// What the host knows about the project when it asks the gate. The gate reads only this.
struct GrantContext {
    /// The project the proposal belongs to; nil (the global thread) is always a card.
    let project: String?
    /// The sessions a grant may message or control: those the Supervisor started under that
    /// grant, or from a card of the grant's goal. Never a session the user started.
    let ownSessions: (SupervisorGrant) -> Set<String>
    /// The goal a plan step belongs to, nil when the step is unknown.
    let goalOfStep: (UUID) -> UUID?
    /// Whether the project's folder is trusted for Codex. False unless the host checked it.
    let codexTrusted: Bool
    /// The model and effort a session of this project gets when a brief names none.
    let defaultModel: String?
    let defaultEffort: String?
}

/// Decides whether a proposal the brain made is carried out under a standing grant the user
/// gave, or stays a card. Pure: it reads only its arguments.
///
/// Only three actions can ever be performed, each by one scope:
/// - `.startBrief` by `startSessions`: the brief's mode is one of the grant's modes, it runs
///   in a worktree when the grant says `worktreeOnly`, the grant's `uses` are under `max`, its
///   agent is `.claude` (or the folder is trusted for Codex), it costs no more than the
///   project's defaults (`costsNoMore`), and, for a grant given for a goal, its step is one
///   of that goal's.
/// - `.replyToSession` by `messageOwnSessions`: to one of the grant's own sessions, with
///   fewer uses in the last hour than `maxPerHour`.
/// - `.sessionControl` by `controlOwnSessions`: `interrupt` or `compact`, of one of the
///   grant's own sessions.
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

    /// Efforts from cheapest to dearest. An effort not listed here is compared by name only.
    static let effortOrder = ["minimal", "low", "medium", "high", "xhigh", "max"]

    static func evaluate(
        _ action: ThreadAction, context: GrantContext, grants: [SupervisorGrant], usage: GrantUsage,
        budget: BudgetView, enabled: Bool, now: Date
    ) -> Verdict {
        guard enabled, budget == .active, let project = context.project else { return .card }
        let live = grants.filter { $0.projectPath == project && $0.isLive(at: now) }
        let covering = live.filter { covers($0, action, context: context, usage: usage, now: now) }
        let first = covering.min { ($0.expiresAt, $0.id.uuidString) < ($1.expiresAt, $1.id.uuidString) }
        return first.map { .perform(grantId: $0.id) } ?? .card
    }

    /// A brief names no model, or the project's default; and no effort, the default, or one
    /// listed in `effortOrder` no dearer than a listed default. A cheaper model is a card too:
    /// the gate has no price order of models.
    static func costsNoMore(_ brief: SessionBrief, context: GrantContext) -> Bool {
        let modelOK = brief.model == nil || brief.model == context.defaultModel
        guard let effort = brief.effort, effort != context.defaultEffort else { return modelOK }
        guard let rank = effortOrder.firstIndex(of: effort),
              let ceiling = context.defaultEffort.flatMap(effortOrder.firstIndex(of:)) else { return false }
        return modelOK && rank <= ceiling
    }

    private static func covers(
        _ grant: SupervisorGrant, _ action: ThreadAction, context: GrantContext, usage: GrantUsage, now: Date
    ) -> Bool {
        switch (action, grant.scope) {
        case (.startBrief(let brief), .startSessions(let max, let modes, let worktreeOnly)):
            return grant.uses < max && modes.contains(brief.mode) && SessionBrief.allowedModes.contains(brief.mode)
                && (!worktreeOnly || brief.isolation == .worktree) && (brief.agent == .claude || context.codexTrusted)
                && costsNoMore(brief, context: context) && isInGoal(brief, of: grant, context: context)
        case (.replyToSession(let sessionId, _), .messageOwnSessions(let maxPerHour)):
            return context.ownSessions(grant).contains(sessionId) && usage.usesInLastHour(of: grant.id, now: now) < maxPerHour
        case (.sessionControl(let sessionId, let control, _), .controlOwnSessions):
            return context.ownSessions(grant).contains(sessionId) && isGrantable(control)
        default:
            return false
        }
    }

    /// A grant with no goal takes any brief of its project; one given for a goal only a brief
    /// for a step the host knows belongs to that goal.
    private static func isInGoal(_ brief: SessionBrief, of grant: SupervisorGrant, context: GrantContext) -> Bool {
        guard let goal = grant.goalId else { return true }
        return brief.stepId.flatMap(context.goalOfStep) == goal
    }

    /// Interrupting and compacting only: a model change, stopping a task or a resume stays a card.
    private static func isGrantable(_ control: SessionControl) -> Bool {
        switch control {
        case .interrupt, .compact: true
        case .setModel, .stopTask, .resume: false
        }
    }
}

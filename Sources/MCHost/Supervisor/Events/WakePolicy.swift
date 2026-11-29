import Foundation
import MCProtocol

/// Whether the host may start a turn by itself for a goal (assistant spec §6.3, AR18). Pure.
/// A wake is a thinking turn: it reads and may propose a card, and its answer is one feed
/// item. It never acts.
enum WakePolicy {
    /// At most one wake per goal in this many seconds.
    static let minimumGap: TimeInterval = 5 * 60
    /// At most this many wakes a day, for every goal together (counted from the ledger).
    static let maxPerDay = 24

    /// True only for a goal the user follows that is active, while the budget is `active`,
    /// under the day's cap, and when the goal's last wake (if any) was `minimumGap` or more
    /// ago. A last wake dated after `now` (the clock went back) is too recent.
    static func decide(goal: Goal, lastWake: Date?, wakesToday: Int, budget: BudgetView, now: Date) -> Bool {
        guard goal.follows, goal.status == .active, budget == .active, wakesToday < maxPerDay else { return false }
        guard let lastWake else { return true }
        return now.timeIntervalSince(lastWake) >= minimumGap
    }
}

/// What the host last saw of the board's active goals, so each tick can tell what changed
/// (`observe`). The first look at a goal (after a start, or once it is active again) only
/// records it: nothing that was already so is told as news.
struct FollowWatch: Sendable {
    /// The active goals already looked at.
    private(set) var goals: Set<UUID> = []
    /// The status each linked session had at the last look.
    private(set) var sessions: [String: SessionStatus] = [:]
    /// The derived status each step had at the last look (none when it had none).
    private(set) var steps: [UUID: DerivedStatus] = [:]
    /// When each goal was last woken for.
    var lastWake: [UUID: Date] = [:]
    /// Goals with news that may wake them (`SupervisorEvent.wakes`), with their thread, since
    /// their last wake or the thread's last turn.
    var wanted: [UUID: ThreadKey] = [:]

    /// One look at `plans` (derived) and the sessions the host lists: the events of the
    /// active goals since the last look, each with its goal. A step whose derived status
    /// changed to a status is a step event; a linked session whose status changed to one that
    /// is a `SessionChange` is a session event.
    mutating func observe(_ plans: [GoalWithSteps], sessions listed: [SessionInfo]) -> [(goal: Goal, event: SupervisorEvent)] {
        let byId = SupervisorService.statuses(listed)
        let active = plans.filter { $0.goal.status == .active }
        var found: [(goal: Goal, event: SupervisorEvent)] = []
        var seenSessions: [String: SessionStatus] = [:]
        var seenSteps: [UUID: DerivedStatus] = [:]
        for plan in active {
            let known = goals.contains(plan.goal.id)
            for step in plan.steps {
                if let status = step.derived {
                    seenSteps[step.id] = status
                    if known, steps[step.id] != status { found.append((plan.goal, .step(id: step.id, status: status))) }
                }
                guard let id = step.sessionId, let status = byId[id] else { continue }
                seenSessions[id] = status
                if known, sessions[id] != status, let change = SupervisorEvent.SessionChange(status) {
                    found.append((plan.goal, .session(id: id, step: step.id, change: change)))
                }
            }
        }
        goals = Set(active.map(\.goal.id))
        sessions = seenSessions
        steps = seenSteps
        lastWake = lastWake.filter { goals.contains($0.key) }
        wanted = wanted.filter { goals.contains($0.key) }
        return found
    }

    /// Forgets the news of every goal of `thread`: its turn took the events.
    mutating func told(_ thread: ThreadKey) {
        wanted = wanted.filter { $0.value != thread }
    }
}

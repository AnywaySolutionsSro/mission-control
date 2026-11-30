import Foundation
import MCProtocol

/// The fields a `saveGoal` edit changes: only those are shown before the host confirms them,
/// so an edit never puts back what another edit of the same goal changed.
struct GoalChanges: OptionSet, Sendable, Hashable {
    let rawValue: Int
    static let title = GoalChanges(rawValue: 1)
    static let status = GoalChanges(rawValue: 2)
    /// A new goal.
    static let created = GoalChanges(rawValue: 4)
}

/// One edit the user made on the board, applied on screen at once and kept until the host's
/// board shows it (`isReflected`, in order per item) or the host refuses it (rolled back by its
/// request and item, oldest first).
enum BoardEdit: Equatable, Sendable {
    case saveGoal(Goal, changes: GoalChanges)
    case setStep(id: UUID, status: ManualStatus)
    case removeGoal(UUID)
    case followGoal(id: UUID, on: Bool)
    /// The user's order of one project's goals.
    case orderGoals([UUID])

    /// The goal or step the request names: what a refusal's `HostErrorSubject.itemId` holds.
    var itemId: UUID {
        switch self {
        case .saveGoal(let goal, _): goal.id
        case .setStep(let id, _): id
        case .removeGoal(let id): id
        case .followGoal(let id, _): id
        case .orderGoals(let ids): ids.first ?? UUID()
        }
    }

    /// The request that carries it.
    var message: ClientMessage {
        switch self {
        case .saveGoal(let goal, _): .saveGoal(goal)
        case .setStep(let id, let status): .setStep(id: id, status: status)
        case .removeGoal(let id): .removeGoal(id: id)
        case .followGoal(let id, let on): .followGoal(id: id, on: on)
        case .orderGoals(let ids): .orderGoals(ids: ids)
        }
    }

    /// The board with this edit made. A new goal goes last; an edit of a goal or step the
    /// board does not hold changes nothing (a save on a removed goal makes no ghost).
    func applied(to goals: [GoalWithSteps]) -> [GoalWithSteps] {
        switch self {
        case .saveGoal(let goal, let changes):
            guard goals.contains(where: { $0.id == goal.id }) else {
                return changes.contains(.created) ? goals + [GoalWithSteps(goal: goal, steps: [])] : goals
            }
            return goals.map { plan in
                guard plan.id == goal.id else { return plan }
                let title = changes.contains(.title) ? goal.title : nil
                let status = changes.contains(.status) ? goal.status : nil
                return GoalWithSteps(goal: plan.goal.with(title: title, status: status), steps: plan.steps)
            }
        case .setStep(let id, let status):
            return goals.map { plan in
                GoalWithSteps(goal: plan.goal, steps: plan.steps.map { $0.id == id ? $0.with(manual: status) : $0 })
            }
        case .removeGoal(let id):
            return goals.filter { $0.id != id }
        case .followGoal(let id, let on):
            return goals.map { $0.id == id ? GoalWithSteps(goal: $0.goal.with(follows: on), steps: $0.steps) : $0 }
        case .orderGoals(let ids):
            return Self.reordered(goals, ids)
        }
    }

    /// `goals` with those `ids` names put in that order, in the places they held; the others
    /// stay where they are.
    static func reordered(_ goals: [GoalWithSteps], _ ids: [UUID]) -> [GoalWithSteps] {
        let byId = Dictionary(goals.map { ($0.id, $0) }) { first, _ in first }
        let moving = ids.compactMap { byId[$0] }
        let ranked = Set(moving.map(\.id))
        let places = goals.indices.filter { ranked.contains(goals[$0].id) }
        var result = goals
        for (place, goal) in zip(places, moving) {
            result[place] = goal
        }
        return result
    }

    /// The host's board already shows this edit (or, for a change of a goal it no longer
    /// holds, never will: nothing is left to show).
    func isReflected(in goals: [GoalWithSteps]) -> Bool {
        switch self {
        case .saveGoal(let goal, let changes):
            guard let found = goals.first(where: { $0.id == goal.id })?.goal else { return !changes.contains(.created) }
            return (!changes.contains(.title) || found.title == goal.title) && (!changes.contains(.status) || found.status == goal.status)
        case .setStep(let id, let status):
            return goals.contains { $0.steps.contains { $0.id == id && $0.manual == status } }
        case .removeGoal(let id):
            return !goals.contains { $0.id == id }
        case .followGoal(let id, let on):
            return goals.contains { $0.id == id && $0.goal.follows == on }
        case .orderGoals(let ids):
            let present = ids.filter { id in goals.contains { $0.id == id } }
            let shown = Set(ids)
            return goals.map(\.id).filter(shown.contains) == present
        }
    }
}

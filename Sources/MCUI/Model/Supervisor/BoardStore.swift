import Foundation
import MCProtocol
import Observation

/// One edit the user made on the board, applied on screen at once and kept until the host's
/// board shows it (`isReflected`) or the host refuses it (rolled back by its item id).
enum BoardEdit: Equatable, Sendable {
    case saveGoal(Goal)
    case setStep(id: UUID, status: ManualStatus)
    case removeGoal(UUID)
    case followGoal(id: UUID, on: Bool)
    /// The user's order of one project's goals.
    case orderGoals([UUID])

    /// The goal or step the request names: what a refusal's `HostErrorSubject.itemId` holds.
    var itemId: UUID {
        switch self {
        case .saveGoal(let goal): goal.id
        case .setStep(let id, _): id
        case .removeGoal(let id): id
        case .followGoal(let id, _): id
        case .orderGoals(let ids): ids.first ?? UUID()
        }
    }

    /// The request that carries it.
    var message: ClientMessage {
        switch self {
        case .saveGoal(let goal): .saveGoal(goal)
        case .setStep(let id, let status): .setStep(id: id, status: status)
        case .removeGoal(let id): .removeGoal(id: id)
        case .followGoal(let id, let on): .followGoal(id: id, on: on)
        case .orderGoals(let ids): .orderGoals(ids: ids)
        }
    }

    /// The board with this edit made. A new goal goes last; an edit of a goal or step the
    /// board does not hold changes nothing.
    func applied(to goals: [GoalWithSteps]) -> [GoalWithSteps] {
        switch self {
        case .saveGoal(let goal):
            guard goals.contains(where: { $0.id == goal.id }) else { return goals + [GoalWithSteps(goal: goal, steps: [])] }
            return goals.map { $0.id == goal.id ? GoalWithSteps(goal: goal.with(revision: $0.goal.revision), steps: $0.steps) : $0 }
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
        let places = goals.indices.filter { index in moving.contains { $0.id == goals[index].id } }
        var result = goals
        for (place, goal) in zip(places, moving) {
            result[place] = goal
        }
        return result
    }

    /// The host's board already shows this edit.
    func isReflected(in goals: [GoalWithSteps]) -> Bool {
        switch self {
        case .saveGoal(let goal):
            guard let found = goals.first(where: { $0.id == goal.id })?.goal else { return false }
            return found.title == goal.title && found.status == goal.status && found.follows == goal.follows
        case .setStep(let id, let status):
            return goals.contains { $0.steps.contains { $0.id == id && $0.manual == status } }
        case .removeGoal(let id):
            return !goals.contains { $0.id == id }
        case .followGoal(let id, let on):
            return goals.contains { $0.id == id && $0.goal.follows == on }
        case .orderGoals(let ids):
            let shown = Set(ids)
            return goals.map(\.id).filter(shown.contains) == ids.filter { id in goals.contains { $0.id == id } }
        }
    }
}

/// The board as this client knows it (spec §8.3, §8.6): the host's goals (`boardState`, then
/// one `goalUpdated` or `goalRemoved` per change) with the user's own edits laid over them
/// until the host confirms or refuses each. Nothing here sends: `AppModel+SupervisorBoard` does.
@MainActor
@Observable
public final class GoalBoardStore {
    /// Goals this client keeps; the host holds at most `BoardLimits.goals` open ones.
    static let maxGoals = 256
    /// Edits waiting for the host.
    static let maxPending = 64

    /// The goals as the host last sent them, in its order.
    public private(set) var confirmed: [GoalWithSteps] = []
    /// The user's edits the host has neither shown nor refused, oldest first.
    private(set) var pending: [BoardEdit] = []
    /// The first `boardState` arrived since the board was opened.
    public private(set) var hasLoaded = false
    /// The row the board's keys act on: a goal's or a step's id.
    public private(set) var selection: UUID?
    /// The board's list has the keyboard (the user clicked it or moved to it).
    public internal(set) var hasKeyboard = false
    /// The project whose goals a view shows; nil for every goal.
    public internal(set) var projectPath: String?
    /// Goals whose steps the user folded away (`←`); kept while the board is open.
    public internal(set) var collapsed: Set<UUID> = []
    /// A view wants the board.
    @ObservationIgnored var isSubscribed = false
    /// `openBoard` was sent on this link, and `closeBoard` not since.
    @ObservationIgnored var isOpenOnHost = false

    public init() {}

    /// What the board shows: the host's goals with the waiting edits made.
    public var goals: [GoalWithSteps] {
        pending.reduce(confirmed) { $1.applied(to: $0) }
    }

    /// The goals a view shows: those of `projectPath` (all when nil), dropped ones left out.
    public var shownGoals: [GoalWithSteps] {
        goals.filter { ($0.goal.projectPath == projectPath || projectPath == nil) && $0.goal.status != .dropped }
    }

    // MARK: The host's messages

    /// Takes a board message; false for any other.
    func apply(_ message: ServerMessage) -> Bool {
        switch message {
        case .boardState(let goals):
            confirmed = Array(goals.prefix(Self.maxGoals))
            hasLoaded = true
        case .goalUpdated(let goal):
            if let index = confirmed.firstIndex(where: { $0.id == goal.id }) {
                confirmed[index] = goal
            } else if confirmed.count < Self.maxGoals {
                confirmed.append(goal)
            }
        case .goalRemoved(let id):
            confirmed.removeAll { $0.id == id }
        case .goalsOrdered(let ids):
            confirmed = BoardEdit.reordered(confirmed, Array(ids.prefix(BoardLimits.orderedGoals)))
        default:
            return false
        }
        pending.removeAll { $0.isReflected(in: confirmed) }
        keepSelection()
        return true
    }

    // MARK: Edits

    /// Shows `edit` at once, until the host confirms or refuses it. False when too many wait.
    func begin(_ edit: BoardEdit) -> Bool {
        guard pending.count < Self.maxPending else { return false }
        pending.append(edit)
        keepSelection()
        return true
    }

    /// The host refused the edit of `itemId` (nil: an older host named none, so every waiting
    /// edit goes): the board shows the host's state again.
    func rollBack(itemId: String?) {
        guard let itemId else {
            pending.removeAll()
            return
        }
        if let index = pending.firstIndex(where: { $0.itemId.uuidString == itemId }) {
            pending.remove(at: index)
        }
        keepSelection()
    }

    /// The link went down or the board was closed: what waits is forgotten with the board.
    func reset() {
        confirmed = []
        pending = []
        hasLoaded = false
        selection = nil
        hasKeyboard = false
        collapsed = []
    }

    /// Folds or unfolds a goal's steps; a selected step of a folded goal hands the selection
    /// to its goal.
    func setCollapsed(_ id: UUID, _ folded: Bool) {
        if folded {
            if let selection, selectedGoal?.id == id, selection != id { self.selection = id }
            collapsed.insert(id)
        } else {
            collapsed.remove(id)
        }
    }

    /// The ids of the shown goals, in order: what a move reorders.
    var shownGoalIds: [UUID] {
        shownGoals.map(\.id)
    }

    // MARK: Selection

    /// The board's rows in the order the keys walk them: each goal, then its steps.
    var rowIds: [UUID] {
        shownGoals.flatMap { [$0.id] + (collapsed.contains($0.id) ? [] : $0.steps.sorted { $0.order < $1.order }.map(\.id)) }
    }

    func select(_ id: UUID?) {
        selection = id.flatMap { rowIds.contains($0) ? $0 : nil }
    }

    /// `j` / `k`: the next or previous row, from the first or last when none is selected.
    func move(by step: Int) {
        let rows = rowIds
        guard !rows.isEmpty else { return }
        guard let current = selection, let index = rows.firstIndex(of: current) else {
            selection = step > 0 ? rows.first : rows.last
            return
        }
        selection = rows[min(max(index + step, 0), rows.count - 1)]
    }

    /// The selected goal, or the goal of the selected step.
    var selectedGoal: GoalWithSteps? {
        guard let selection else { return nil }
        return shownGoals.first { $0.id == selection || $0.steps.contains { $0.id == selection } }
    }

    var selectedStep: GoalStep? {
        guard let selection else { return nil }
        return shownGoals.lazy.flatMap(\.steps).first { $0.id == selection }
    }

    private func keepSelection() {
        if let selection, !rowIds.contains(selection) {
            self.selection = nil
        }
    }
}

/// What the board derives on the client, as the host does (`StepStatus`): what counts as
/// done, and the plan's next step.
enum BoardProgress {
    /// Marked done or skipped by the user, or a session that finished with nothing to review.
    static func isDone(_ step: GoalStep) -> Bool {
        step.manual != .todo || step.derived == .finished
    }

    /// The first step, by order, still to do, with no work in flight and every dependency done.
    static func next(in steps: [GoalStep]) -> GoalStep? {
        let done = Set(steps.filter(isDone).map(\.id))
        let inFlight: Set<DerivedStatus> = [.running, .needsYou, .finished]
        return steps.sorted { $0.order < $1.order }.first { step in
            step.manual == .todo && !(step.derived.map(inFlight.contains) ?? false) && step.dependsOn.allSatisfy(done.contains)
        }
    }

    /// Done steps of the plan, and all of them.
    static func counts(_ plan: GoalWithSteps) -> (done: Int, total: Int) {
        (plan.steps.filter(isDone).count, plan.steps.count)
    }
}

extension Goal {
    func with(title: String? = nil, status: Status? = nil, follows: Bool? = nil, revision: Int? = nil) -> Goal {
        Goal(
            id: id, title: title ?? self.title, projectPath: projectPath, status: status ?? self.status,
            follows: follows ?? self.follows, createdAt: createdAt, revision: revision ?? self.revision)
    }
}

extension GoalStep {
    func with(manual: ManualStatus) -> GoalStep {
        GoalStep(
            id: id, goalId: goalId, order: order, title: title, note: note, workflow: workflow, dependsOn: dependsOn,
            manual: manual, sessionId: sessionId, derived: derived)
    }
}

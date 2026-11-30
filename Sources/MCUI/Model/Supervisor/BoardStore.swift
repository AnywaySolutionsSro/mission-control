import Foundation
import MCProtocol
import Observation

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
    /// Goals removed here whose Undo toast is still up: hidden, not sent yet.
    public internal(set) var hidden: Set<UUID> = []
    /// How many views and cards want the board now (a board view, a plan card of a goal).
    @ObservationIgnored var wanting = 0
    /// `openBoard` was sent on this link, and `closeBoard` not since.
    @ObservationIgnored var isOpenOnHost = false

    public init() {}

    /// What the board shows: the host's goals with the waiting edits made.
    public var goals: [GoalWithSteps] {
        pending.reduce(confirmed) { $1.applied(to: $0) }
    }

    /// The goals a view shows: those of `projectPath` (all when nil), dropped ones left out.
    public var shownGoals: [GoalWithSteps] {
        goals.filter {
            ($0.goal.projectPath == projectPath || projectPath == nil) && $0.goal.status != .dropped && !hidden.contains($0.id)
        }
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
        confirm()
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

    /// Drops the edits the host's board shows, in order per item: an edit waits while an
    /// older edit of the same goal or step is not shown yet.
    private func confirm() {
        var waiting: Set<UUID> = []
        pending = pending.filter { edit in
            if waiting.contains(edit.itemId) { return true }
            if edit.isReflected(in: confirmed) { return false }
            waiting.insert(edit.itemId)
            return true
        }
    }

    /// The host refused request `request` about `itemId`: the oldest waiting edit of that kind
    /// and item goes, and the board shows the host's state for it again. An older host's error
    /// names neither: every waiting edit goes. The selection stays where it can.
    func rollBack(request: String?, itemId: String?) {
        guard request != nil || itemId != nil else {
            pending.removeAll()
            return keepSelection()
        }
        if let index = pending.firstIndex(where: { edit in
            (request.map { edit.message.requestName == $0 } ?? true) && (itemId.map { edit.itemId.uuidString == $0 } ?? true)
        }) {
            pending.remove(at: index)
        }
        keepSelection()
    }

    /// The link went down: what was sent may never be answered, so the board shows the host's
    /// last state; the next `boardState` brings it up to date.
    func dropPending() {
        pending.removeAll()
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
        hidden = []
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

    /// The ids of the open goals of `projectPath`, in order: what an order names (closed goals
    /// are not ordered).
    var projectGoalIds: [UUID] {
        goals.filter { $0.goal.projectPath == projectPath && Self.isOpen($0.goal) }.map(\.id)
    }

    static func isOpen(_ goal: Goal) -> Bool {
        goal.status != .done && goal.status != .dropped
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

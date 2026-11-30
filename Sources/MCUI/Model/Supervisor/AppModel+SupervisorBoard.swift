import Foundation
import MCProtocol

/// A goal's title being typed on the board: a new goal (`goalId` nil) or a new title.
public struct GoalEditor: Equatable, Sendable {
    public let goalId: UUID?
    public let projectPath: String?
    public var text: String
}

/// The goals board (spec §8.3, §8.6): open while a view shows it, edits applied on screen at
/// once and rolled back when the host refuses them, and its keys from `ShortcutCatalog`.
/// Every request is sent only to a host that serves it (`ClientMessage.isServed(by:)`).
extension AppModel {
    // MARK: Subscription

    /// A view shows the board, of `projectPath`'s goals (nil: every goal).
    public func openBoard(projectPath: String?) {
        board.projectPath = projectPath
        board.isSubscribed = true
        syncBoardSubscription()
    }

    /// The view went away: the host stops sending, and the board is forgotten.
    public func closeBoard() {
        guard board.isSubscribed else { return }
        board.isSubscribed = false
        if board.isOpenOnHost { sendAssistant(.closeBoard) }
        board.isOpenOnHost = false
        board.reset()
    }

    /// Asks for the board once the link is up and the host announced it serves it (after a
    /// reconnect, or a feature announcement that came after the view opened).
    func syncBoardSubscription() {
        guard board.isSubscribed, !board.isOpenOnHost, sendAssistant(.openBoard) else { return }
        board.isOpenOnHost = true
    }

    func boardLinkLost() {
        board.isOpenOnHost = false
        boardEditor = nil
    }

    // MARK: Edits

    /// Shows `edit` at once and sends it; nothing when the host cannot take it now.
    func editBoard(_ edit: BoardEdit) {
        guard connection == .connected, edit.message.isServed(by: hostFeatures), board.begin(edit) else { return }
        if !sendAssistant(edit.message) { board.rollBack(itemId: edit.itemId.uuidString) }
    }

    /// A step marked done, or to do again.
    public func toggleStepDone(_ step: GoalStep) {
        editBoard(.setStep(id: step.id, status: step.manual == .todo ? .done : .todo))
    }

    /// A goal marked done, or active again.
    public func toggleGoalDone(_ goal: Goal) {
        editBoard(.saveGoal(goal.with(status: goal.status == .done ? .active : .done)))
    }

    public func toggleFollow(_ goal: Goal) {
        editBoard(.followGoal(id: goal.id, on: !goal.follows))
    }

    public func removeGoal(_ id: UUID) {
        editBoard(.removeGoal(id))
    }

    /// ⌥↑ / ⌥↓: the goal moves one place among the shown goals; the new order is sent whole.
    public func moveGoal(_ id: UUID, by step: Int) {
        var ids = board.shownGoalIds
        guard let index = ids.firstIndex(of: id), ids.indices.contains(index + step), ids.count <= BoardLimits.orderedGoals
        else { return }
        ids.swapAt(index, index + step)
        editBoard(.orderGoals(ids))
    }

    /// The chevron of a goal: its steps fold away, or come back.
    public func toggleCollapsed(_ id: UUID) {
        board.setCollapsed(id, !board.collapsed.contains(id))
    }

    /// The host refused a board edit: the board shows its state again.
    func boardEditRefused(_ subject: HostErrorSubject) {
        guard subject.answers(RequestName.saveGoal, "setStep", "removeGoal", "followGoal", RequestName.orderGoals) else { return }
        board.rollBack(itemId: subject.itemId)
    }

    // MARK: Typing a title

    /// The board takes edits now: the link is up and the host serves the board.
    public var canEditBoard: Bool {
        connection == .connected && hostServesAssistant
    }

    /// The title field changed; a title past twice its limit is not kept growing.
    public func updateGoalEditor(_ text: String) {
        guard boardEditor != nil, text.utf8.count <= BoardLimits.titleBytes * 2 else { return }
        boardEditor?.text = text
    }

    public func beginNewGoal() {
        guard hostServesAssistant else { return }
        boardEditor = GoalEditor(goalId: nil, projectPath: board.projectPath, text: "")
    }

    public func beginEditGoal(_ goal: Goal) {
        guard hostServesAssistant else { return }
        boardEditor = GoalEditor(goalId: goal.id, projectPath: goal.projectPath, text: goal.title)
    }

    public func cancelGoalEditor() {
        boardEditor = nil
    }

    /// Return in the title field: a new goal, or the goal's new title. A title is 1 to
    /// `BoardLimits.titleBytes` bytes once trimmed; anything else keeps the field open.
    public func commitGoalEditor() {
        guard let editor = boardEditor else { return }
        let title = editor.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.utf8.count <= BoardLimits.titleBytes else { return }
        boardEditor = nil
        guard let id = editor.goalId else {
            let goal = Goal(id: UUID(), title: title, projectPath: editor.projectPath, status: .active, follows: false, createdAt: clock())
            return editBoard(.saveGoal(goal))
        }
        guard let goal = board.confirmed.first(where: { $0.id == id })?.goal, goal.title != title else { return }
        editBoard(.saveGoal(goal.with(title: title)))
    }

    // MARK: Keys

    /// A key while the board has the keyboard. True when it was one of the board's keys.
    public func boardKey(_ input: KeyInput) -> Bool {
        guard let intent = AssistantKeys.intent(for: input, in: .board) else { return false }
        switch intent {
        case .moveNext: board.move(by: 1)
        case .movePrevious: board.move(by: -1)
        case .boardOpen: openSelectedStep()
        case .newGoal: beginNewGoal()
        case .editGoal: board.selectedGoal.map { beginEditGoal($0.goal) }
        case .markDone: markSelectedDone()
        case .toggleFollow: board.selectedGoal.map { toggleFollow($0.goal) }
        case .removeGoal: board.selectedGoal.map { removeGoal($0.id) }
        case .moveGoalUp, .moveGoalDown:
            if let goal = board.selectedGoal, board.selection == goal.id { moveGoal(goal.id, by: intent == .moveGoalUp ? -1 : 1) }
        case .collapseGoal, .expandGoal: board.selectedGoal.map { board.setCollapsed($0.id, intent == .collapseGoal) }
        default: leaveBoard()
        }
        return true
    }

    /// The board takes the keyboard (a click on it), on `row` when given.
    public func takeBoard(row: UUID? = nil) {
        if let row { board.select(row) }
        board.hasKeyboard = true
    }

    public func leaveBoard() {
        board.hasKeyboard = false
        blurToken += 1
    }

    private func markSelectedDone() {
        if let step = board.selectedStep {
            toggleStepDone(step)
        } else if let plan = board.selectedGoal {
            toggleGoalDone(plan.goal)
        }
    }

    /// Return on a step: its brief's card when one is open, else (a step still to do with no
    /// session) asks the Supervisor for its brief. A step with a session opens that session.
    public func openSelectedStep() {
        guard let step = board.selectedStep, let plan = board.selectedGoal else { return }
        let surface: CardSurface = plan.goal.projectPath == nil ? .panel : .project
        if let record = openBrief(for: step.id) {
            board.hasKeyboard = false
            return focusCard(record, on: surface)
        }
        if let session = step.sessionId, sessions.contains(where: { $0.id == session }) {
            return select(session: session)
        }
        guard step.manual == .todo, step.sessionId == nil, connection == .connected else { return }
        let number = (plan.steps.sorted { $0.order < $1.order }.firstIndex { $0.id == step.id } ?? 0) + 1
        let text = "Write the brief for step \(number)"
        if let path = plan.goal.projectPath {
            onSend(.sendThreadMessage(projectPath: path, text: text, ideaId: nil))
        } else {
            onSend(.sendSupervisorMessage(text: text, context: nil))
        }
    }

    /// The open record whose brief (or one of whose briefs) carries step `id`.
    func openBrief(for step: UUID) -> UUID? {
        assistantCards.records.values.first { record in
            record.state == .open && (Self.briefs(of: record.action)?.contains { $0.stepId == step } ?? false)
        }?.id
    }
}

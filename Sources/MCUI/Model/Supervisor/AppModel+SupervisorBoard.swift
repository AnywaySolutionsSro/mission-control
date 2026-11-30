import Foundation
import MCProtocol

/// A goal's title being typed on the board: a new goal (`goalId` nil) or a new title.
public struct GoalEditor: Equatable, Sendable {
    public let goalId: UUID?
    public let projectPath: String?
    public var text: String
}

/// The goals board (spec §8.3, §8.6): open while a view or a plan card wants it, edits applied
/// on screen at once and rolled back when the host refuses them, and its keys from
/// `ShortcutCatalog`. Every request is sent only to a host that serves it
/// (`ClientMessage.isServed(by:)`).
extension AppModel {
    // MARK: Subscription

    /// A board view appears, showing `projectPath`'s goals (nil: every goal).
    public func openBoard(projectPath: String?) {
        board.projectPath = projectPath
        retainBoard()
    }

    /// The view's project changed (another project page): the same board, filtered anew.
    public func showBoard(projectPath: String?) {
        guard board.projectPath != projectPath else { return }
        board.projectPath = projectPath
        board.collapsed = []
        board.hasKeyboard = false
        board.select(nil)
    }

    /// The view went away.
    public func closeBoard() {
        releaseBoard()
    }

    /// One more view or card wants the board: it is asked for once.
    func retainBoard() {
        board.wanting += 1
        syncBoardSubscription()
    }

    /// One fewer wants it: with none left, the host stops sending and the board is forgotten.
    func releaseBoard() {
        guard board.wanting > 0 else { return }
        board.wanting -= 1
        guard board.wanting == 0 else { return }
        if board.isOpenOnHost { sendAssistant(.closeBoard) }
        board.isOpenOnHost = false
        board.reset()
    }

    /// Asks for the board once the link is up and the host announced it serves it (after a
    /// reconnect, or a feature announcement that came after the view opened).
    func syncBoardSubscription() {
        guard board.wanting > 0, !board.isOpenOnHost, sendAssistant(.openBoard) else { return }
        board.isOpenOnHost = true
    }

    /// The link went down: what waited may never be answered, so it is dropped.
    func boardLinkLost() {
        board.isOpenOnHost = false
        board.dropPending()
        boardEditor = nil
    }

    // MARK: Edits

    /// Shows `edit` at once and sends it; nothing when the host cannot take it now.
    func editBoard(_ edit: BoardEdit) {
        guard connection == .connected, edit.message.isServed(by: hostFeatures), board.begin(edit) else { return }
        sendAssistant(edit.message)
    }

    /// A step marked done, or to do again.
    public func toggleStepDone(_ step: GoalStep) {
        editBoard(.setStep(id: step.id, status: step.manual == .todo ? .done : .todo))
    }

    /// A goal marked done, or active again.
    public func toggleGoalDone(_ goal: Goal) {
        editBoard(.saveGoal(goal.with(status: goal.status == .done ? .active : .done), changes: .status))
    }

    public func toggleFollow(_ goal: Goal) {
        editBoard(.followGoal(id: goal.id, on: !goal.follows))
    }

    /// ⌫ on a goal: hidden at once with an Undo toast; sent when the toast goes.
    public func removeGoal(_ id: UUID) {
        guard canEditBoard, board.shownGoals.contains(where: { $0.id == id }) else { return }
        board.hidden.insert(id)
        board.select(nil)
        showUndoToast(
            Self.goalRemovedMessage,
            commit: { [weak self] in self?.sendGoalRemoval(id) },
            undo: { [weak self] in self?.board.hidden.remove(id) })
    }

    /// The toast went: sent now, or the goal comes back when the Studio is out of reach.
    func sendGoalRemoval(_ id: UUID) {
        board.hidden.remove(id)
        guard canEditBoard else { return showToast(.error, Self.goalNotRemovedMessage) }
        editBoard(.removeGoal(id))
    }

    static let goalRemovedMessage = "Goal removed"
    static let goalNotRemovedMessage = "Not connected to the Studio: the goal was not removed."

    /// ⌥↑ / ⌥↓: an open goal moves past its open neighbour among the shown goals; the whole
    /// order of the project's open goals is sent (a closed goal does not move).
    public func moveGoal(_ id: UUID, by step: Int) {
        let shown = board.shownGoals.filter { GoalBoardStore.isOpen($0.goal) }.map(\.id)
        var ids = board.projectGoalIds
        guard let index = shown.firstIndex(of: id), shown.indices.contains(index + step), ids.count <= BoardLimits.orderedGoals,
              let from = ids.firstIndex(of: id), let to = ids.firstIndex(of: shown[index + step]) else { return }
        ids.remove(at: from)
        ids.insert(id, at: to)
        editBoard(.orderGoals(ids))
    }

    /// The chevron of a goal: its steps fold away, or come back.
    public func toggleCollapsed(_ id: UUID) {
        board.setCollapsed(id, !board.collapsed.contains(id))
    }

    /// The host refused a board edit: the oldest such edit of that item goes back.
    func boardEditRefused(_ subject: HostErrorSubject) {
        guard subject.answers(RequestName.saveGoal, "setStep", "removeGoal", "followGoal", RequestName.orderGoals) else { return }
        board.rollBack(request: subject.request, itemId: subject.itemId)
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

    /// Escape in the title field: nothing changes; the board has the keyboard again, on the goal.
    public func cancelGoalEditor() {
        let id = boardEditor?.goalId
        boardEditor = nil
        returnToBoard(on: id)
    }

    /// Return in the title field: a new goal, or the goal's new title. A title is 1 to
    /// `BoardLimits.titleBytes` bytes once trimmed; anything else keeps the field open. The
    /// board then has the keyboard again, on that goal.
    public func commitGoalEditor() {
        guard let editor = boardEditor else { return }
        let title = editor.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.utf8.count <= BoardLimits.titleBytes else { return }
        boardEditor = nil
        guard let id = editor.goalId else {
            let goal = Goal(id: UUID(), title: title, projectPath: editor.projectPath, status: .active, follows: false, createdAt: clock())
            editBoard(.saveGoal(goal, changes: .created))
            return returnToBoard(on: goal.id)
        }
        if let goal = board.goals.first(where: { $0.id == id })?.goal, goal.title != title {
            editBoard(.saveGoal(goal.with(title: title), changes: .title))
        }
        returnToBoard(on: id)
    }

    private func returnToBoard(on id: UUID?) {
        if let id { board.select(id) }
        board.hasKeyboard = true
    }

    // MARK: Keys

    /// A key while the board has the keyboard. True when it was one of the board's keys.
    public func boardKey(_ input: KeyInput) -> Bool {
        guard let intent = AssistantKeys.intent(for: input, in: .board) else { return false }
        let goal = board.selectedGoal
        let onGoal = goal.map { board.selection == $0.id } ?? false
        switch intent {
        case .moveNext: board.move(by: 1)
        case .movePrevious: board.move(by: -1)
        case .boardOpen: openSelectedStep()
        case .newGoal: beginNewGoal()
        case .editGoal: goal.map { beginEditGoal($0.goal) }
        case .markDone: markSelectedDone()
        case .toggleFollow: goal.map { toggleFollow($0.goal) }
        case .removeGoal: if onGoal, let goal { removeGoal(goal.id) }
        case .moveGoalUp, .moveGoalDown: if onGoal, let goal { moveGoal(goal.id, by: intent == .moveGoalUp ? -1 : 1) }
        case .collapseGoal, .expandGoal: goal.map { board.setCollapsed($0.id, intent == .collapseGoal) }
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

    /// Return on a step: its brief's card when one is open (Escape there comes back to the
    /// board), else (a step still to do with no session) asks the Supervisor for its brief in
    /// the project's thread, opening the project's page when the board is the Supervisor
    /// page's. A step with a session opens that session. A goal of no project asks in the
    /// global thread.
    public func openSelectedStep() {
        guard let step = board.selectedStep, let plan = board.selectedGoal else { return }
        if let record = openBrief(for: step.id), projectPage?.projectPath == plan.goal.projectPath {
            board.hasKeyboard = false
            return focusCard(record, on: .project, from: .board)
        }
        if let session = step.sessionId, sessions.contains(where: { $0.id == session }) {
            return isShowingProject ? select(session: session) : openLiveView(sessionId: session)
        }
        guard step.manual == .todo, step.sessionId == nil else { return }
        // Its place in the plan's order, as the board numbers it.
        let number = plan.steps.sorted { $0.order < $1.order }.prefix { $0.id != step.id }.count + 1
        guard let path = plan.goal.projectPath else {
            let title = SupervisorText.line(plan.goal.title, maxLength: BoardLimits.titleBytes)
            return askSupervisor(
                "Write the brief for step \(number) of the goal “\(title)”", context: supervisorContext(for: supervisorTarget),
                returnTo: .none)
        }
        if projectPage?.projectPath != path {
            openProject(path)
            if let record = openBrief(for: step.id) { return focusCard(record, on: .project, from: .board) }
        }
        sendThreadMessage("Write the brief for step \(number)")
    }

    /// The newest open record whose brief (or one of whose briefs) carries step `id`.
    func openBrief(for step: UUID) -> UUID? {
        assistantCards.newestFirst.first { record in
            record.state == .open && (Self.briefs(of: record.action)?.contains { $0.stepId == step } ?? false)
        }?.id
    }
}

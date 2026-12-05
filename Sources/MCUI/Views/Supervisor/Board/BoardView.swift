import MCProtocol
import SwiftUI

/// The goals board on a project page (spec §8.3): each goal with its plan, every step's
/// status as the Studio derives it, and the next step marked. The user edits directly: a
/// click on a row puts the keyboard on the board, then `j`/`k` move, Return opens the step's
/// brief (or asks the Supervisor for one), `n` adds a goal, `e` edits its title, `x` marks
/// done, `f` follows and ⌫ removes. Edits show at once and go back if the Studio refuses
/// them. Nothing here takes the keyboard by itself. Shown only by a host that serves it.
///
/// Compact (the Supervisor page's narrow column), the rows wrap instead of cutting their
/// titles, and with no open goal the board says only "No open goals" beside New goal.
struct BoardView: View {
    let model: AppModel
    let projectPath: String?
    var isCompact = false
    @FocusState private var focused: Bool

    private var board: GoalBoardStore { model.board }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            header
            if !board.hasLoaded {
                quiet(Self.loadingText)
            } else if let empty = Self.emptyText(board, editing: model.boardEditor != nil, compact: isCompact) {
                quiet(empty)
            }
            if let editor = model.boardEditor, editor.goalId == nil {
                GoalTitleField(model: model)
            }
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                ForEach(board.shownGoals) { plan in
                    GoalRow(model: model, plan: plan, isSelected: isSelected(plan.id), isCompact: isCompact, onTap: take)
                    ForEach(Array(Self.shownSteps(plan, in: board).enumerated()), id: \.element.id) { index, step in
                        StepRow(
                            model: model, step: step, number: index + 1, isNext: BoardProgress.next(in: plan.steps)?.id == step.id,
                            isSelected: isSelected(step.id), isCompact: isCompact, onTap: take)
                    }
                }
            }
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onKeyPress(phases: .down, action: handle)
            .onChange(of: focused, focusMoved)
            .onChange(of: board.hasKeyboard, initial: true) { _, has in
                if focused != has { focused = has }
            }
            .onChange(of: model.blurToken, blurred)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Goals")
        }
        .onAppear { model.openBoard(projectPath: projectPath) }
        .onDisappear { model.closeBoard() }
        .onChange(of: projectPath, projectChanged)
    }

    private var header: some View {
        HStack(spacing: Metrics.sm) {
            SectionLabel(title: "Goals")
            Spacer(minLength: Metrics.sm)
            Button(action: model.beginNewGoal) {
                PillLabel(title: "New goal", symbol: "plus", key: Self.newGoalHint(board))
            }
            .buttonStyle(PillStyle(kind: .quiet))
            .disabled(!model.canEditBoard)
            .help("Add a goal to this project's board")
        }
        .padding(.horizontal, Metrics.xs)
    }

    private func quiet(_ text: String) -> some View {
        Text(verbatim: text)
            .font(Typography.secondary)
            .foregroundStyle(Palette.textTertiary)
            .padding(.horizontal, Metrics.xs)
    }

    private func isSelected(_ id: UUID) -> Bool {
        board.hasKeyboard && board.selection == id
    }

    /// A click: the row takes the keyboard, and the board with it.
    func take(_ id: UUID) {
        model.takeBoard(row: id)
        focused = true
    }

    /// The goals list gained or lost the keyboard (a click elsewhere, Tab): the board follows.
    func focusMoved(_ old: Bool, _ has: Bool) {
        model.board.hasKeyboard = has
    }

    /// The window let go of the keyboard: the list lets go too.
    func blurred() {
        focused = false
        model.board.hasKeyboard = false
    }

    /// Another project's page in the same place: the board shows that project's goals.
    func projectChanged(_ old: String?, _ path: String?) {
        model.showBoard(projectPath: path)
    }

    func handle<Event: KeyEventRepresentable>(_ event: Event) -> KeyPress.Result {
        guard model.boardEditor == nil else { return .ignored }
        return model.boardKey(KeyInput(event)) ? .handled : .ignored
    }

    /// A goal's steps in order; none while it is folded.
    static func shownSteps(_ plan: GoalWithSteps, in board: GoalBoardStore) -> [GoalStep] {
        board.collapsed.contains(plan.id) ? [] : plan.steps.sorted { $0.order < $1.order }
    }

    static let loadingText = "Loading goals…"
    static let emptyText = "No goals yet. Add one with New goal, or ask the Supervisor for a plan."
    static let noOpenGoalsText = "No open goals"

    /// The line shown instead of goals: none at all, or (compact) none open; nil while a new
    /// goal's title is being typed or there is something to show.
    static func emptyText(_ board: GoalBoardStore, editing: Bool, compact: Bool) -> String? {
        guard !editing else { return nil }
        if board.shownGoals.isEmpty {
            return compact ? noOpenGoalsText : emptyText
        }
        return compact && !board.shownGoals.contains { GoalBoardStore.isOpen($0.goal) } ? noOpenGoalsText : nil
    }

    /// The key of New goal, shown while the board has the keyboard (the only time it works).
    static func newGoalHint(_ board: GoalBoardStore) -> String? {
        board.hasKeyboard ? AssistantKeys.hint(for: .newGoal, in: .board) : nil
    }
}

/// The title field of a new goal, or of a goal being renamed: Return saves, Escape cancels.
struct GoalTitleField: View {
    @Bindable var model: AppModel
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Goal", text: text)
            .textFieldStyle(.roundedBorder)
            .font(Typography.secondary)
            .focused($focused)
            .onSubmit(model.commitGoalEditor)
            .onExitCommand(perform: model.cancelGoalEditor)
            .onAppear(perform: takeFocus)
            .padding(.horizontal, Metrics.xs)
    }

    /// The field has the keyboard as soon as it shows.
    func takeFocus() {
        focused = true
    }

    var text: Binding<String> {
        Binding(get: { model.boardEditor?.text ?? "" }, set: { model.updateGoalEditor($0) })
    }
}

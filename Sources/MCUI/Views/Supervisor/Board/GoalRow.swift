import MCProtocol
import SwiftUI

/// One goal on the board: its title, how many steps are done, and whether the user follows
/// it. The title is the user's or the Supervisor's words, cleaned, drawn on one line; compact
/// (a narrow column) it wraps, and Follow and the grant key go on a line under it.
struct GoalRow: View {
    let model: AppModel
    let plan: GoalWithSteps
    let isSelected: Bool
    var isCompact = false
    let onTap: (UUID) -> Void

    var body: some View {
        if model.boardEditor?.goalId == plan.id {
            GoalTitleField(model: model)
        } else {
            row
        }
    }

    private var row: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            HStack(alignment: isCompact ? .firstTextBaseline : .center, spacing: Metrics.sm) {
                Button(action: fold) {
                    Image(systemName: isFolded ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Palette.textTertiary)
                        .frame(width: 12)
                }
                .buttonStyle(.plain)
                .help(Self.foldHelp(folded: isFolded))
                .accessibilityLabel(isFolded ? "Unfold the goal's steps" : "Fold the goal's steps")
                Image(systemName: plan.goal.status == .done ? "checkmark.circle.fill" : "target")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(plan.goal.status == .done ? Palette.success : Palette.accent)
                if isCompact {
                    title.fixedSize(horizontal: false, vertical: true)
                } else {
                    title.lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: Metrics.sm)
                if !isCompact { controls }
                Text(verbatim: Self.progress(plan))
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textTertiary)
            }
            if isCompact {
                HStack(spacing: Metrics.sm) { controls }
                    .padding(.leading, 12 + 12 + 2 * Metrics.sm)
            }
        }
        .padding(.horizontal, Metrics.sm)
        .padding(.vertical, Metrics.xs + 2)
        .background(isSelected ? Palette.accentSoft : .clear, in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(perform: tap)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var title: some View {
        Text(verbatim: Self.title(plan.goal))
            .font(Typography.bodyEmphasis)
            .foregroundStyle(plan.goal.status == .done ? Palette.textTertiary : Palette.textPrimary)
    }

    /// Paused, Follow and the grant key.
    @ViewBuilder private var controls: some View {
        if plan.goal.status == .paused {
            Chip(text: "Paused", tone: .neutral, symbol: nil)
        }
        Button(action: follow) {
            Chip(
                text: plan.goal.follows ? "Following" : "Follow", tone: plan.goal.follows ? .accent : .neutral,
                symbol: plan.goal.follows ? "eye.fill" : "eye")
        }
        .buttonStyle(.plain)
        .disabled(!model.canEditBoard)
        .help(Self.followHelp(plan.goal))
        if model.grantsAvailable, plan.goal.projectPath != nil, plan.goal.status == .active {
            Button(action: grant) {
                Image(systemName: "key")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.textTertiary)
            }
            .buttonStyle(.plain)
            .help(Self.grantHelp)
            .accessibilityLabel(Self.grantHelp)
        }
    }

    static let grantHelp = "Let the Supervisor run this…"

    /// A click: the row takes the keyboard (`BoardView.take`).
    func tap() {
        onTap(plan.id)
    }

    func grant() {
        model.openGrantSheet(for: plan.goal)
    }

    static func title(_ goal: Goal) -> String {
        SupervisorText.line(goal.title, maxLength: BoardLimits.titleBytes)
    }

    static func progress(_ plan: GoalWithSteps) -> String {
        let counts = BoardProgress.counts(plan)
        return "\(counts.done) / \(counts.total)"
    }

    static func followHelp(_ goal: Goal) -> String {
        let key = ShortcutCatalog.helpSuffix(AssistantKeys.hint(for: .toggleFollow, in: .board))
        return goal.follows
            ? "The Supervisor follows this goal: it looks again when a step's session finishes" + key
            : "Follow this goal: the Supervisor looks again when a step's session finishes" + key
    }

    private var isFolded: Bool {
        model.board.collapsed.contains(plan.id)
    }

    /// The fold's help, with its key from the catalog.
    static func foldHelp(folded: Bool) -> String {
        let intent: KeyIntent = folded ? .expandGoal : .collapseGoal
        let key = ShortcutCatalog.helpSuffix(AssistantKeys.hint(for: intent, in: .board))
        return (folded ? "Show the goal's steps" : "Hide the goal's steps") + key
    }

    func follow() {
        model.toggleFollow(plan.goal)
    }

    func fold() {
        model.toggleCollapsed(plan.id)
    }
}

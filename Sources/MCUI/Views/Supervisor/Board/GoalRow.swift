import MCProtocol
import SwiftUI

/// One goal on the board: its title, how many steps are done, and whether the user follows
/// it. The title is the user's or the Supervisor's words, drawn on one line, cleaned.
struct GoalRow: View {
    let model: AppModel
    let plan: GoalWithSteps
    let isSelected: Bool
    let onTap: (UUID) -> Void

    var body: some View {
        if model.boardEditor?.goalId == plan.id {
            GoalTitleField(model: model)
        } else {
            row
        }
    }

    private var row: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: plan.goal.status == .done ? "checkmark.circle.fill" : "target")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(plan.goal.status == .done ? Palette.success : Palette.accent)
            Text(verbatim: Self.title(plan.goal))
                .font(Typography.bodyEmphasis)
                .foregroundStyle(plan.goal.status == .done ? Palette.textTertiary : Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: Metrics.sm)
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
            Text(verbatim: Self.progress(plan))
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textTertiary)
        }
        .padding(.horizontal, Metrics.sm)
        .padding(.vertical, Metrics.xs + 2)
        .background(isSelected ? Palette.accentSoft : .clear, in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { onTap(plan.id) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    static func title(_ goal: Goal) -> String {
        SupervisorText.line(goal.title, maxLength: BoardLimits.titleBytes)
    }

    static func progress(_ plan: GoalWithSteps) -> String {
        let counts = BoardProgress.counts(plan)
        return "\(counts.done) / \(counts.total)"
    }

    static func followHelp(_ goal: Goal) -> String {
        let key = AssistantKeys.hint(for: .toggleFollow, in: .board).map { " (\($0))" } ?? ""
        return goal.follows
            ? "The Supervisor follows this goal: it looks again when a step's session finishes" + key
            : "Follow this goal: the Supervisor looks again when a step's session finishes" + key
    }

    func follow() {
        model.toggleFollow(plan.goal)
    }
}

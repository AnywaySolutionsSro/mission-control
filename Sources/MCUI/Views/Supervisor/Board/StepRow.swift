import MCProtocol
import SwiftUI

/// One step of a goal's plan: its number, title, workflow and status. The status is the
/// Studio's (from the step's session) or the user's mark; the model never sets it. The next
/// step says so, with the key that opens its brief.
struct StepRow: View {
    let model: AppModel
    let step: GoalStep
    let number: Int
    let isNext: Bool
    let isSelected: Bool
    let onTap: (UUID) -> Void

    var body: some View {
        let status = Self.status(step, isNext: isNext)
        HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
            Image(systemName: status.symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(status.tone.foreground)
                .frame(width: 14)
            Text(verbatim: "\(number)")
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textTertiary)
            Text(verbatim: SupervisorText.line(step.title, maxLength: BoardLimits.titleBytes))
                .font(Typography.secondary)
                .foregroundStyle(BoardProgress.isDone(step) ? Palette.textTertiary : Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: Metrics.sm)
            Text(verbatim: step.workflow.rawValue + " · " + status.label)
                .font(Typography.small)
                .foregroundStyle(status.tone == .neutral ? Palette.textTertiary : status.tone.foreground)
                .lineLimit(1)
            if isNext, isSelected, let key = AssistantKeys.hint(for: .boardOpen, in: .board) {
                KeyCap(label: key)
            }
        }
        .padding(.leading, Metrics.lg)
        .padding(.trailing, Metrics.sm)
        .padding(.vertical, Metrics.xxs + 1)
        .background(isSelected ? Palette.accentSoft : .clear, in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(perform: tap)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// A click: the row takes the keyboard (`BoardView.take`).
    func tap() {
        onTap(step.id)
    }

    /// What the row says about the step: the user's mark first, then what its session derived,
    /// then whether it is next.
    static func status(_ step: GoalStep, isNext: Bool) -> (label: String, symbol: String, tone: ChipTone) {
        switch (step.manual, step.derived) {
        case (.done, _): ("done", "checkmark", .success)
        case (.skipped, _): ("skipped", "arrow.uturn.right", .neutral)
        case (_, .finished?): ("done", "checkmark", .success)
        case (_, .running?): ("running", "circle.fill", .accent)
        case (_, .needsYou?): ("needs you", "diamond.fill", .signal)
        case (_, .failed?): ("failed", "xmark", .danger)
        case (_, .proposed?): ("brief proposed", "circle.dotted", .violet)
        case (.todo, nil): isNext ? ("next", "circle", .accent) : ("to do", "circle", .neutral)
        }
    }
}

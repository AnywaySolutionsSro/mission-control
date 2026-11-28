import SwiftUI

/// A run of tool calls as the conversation draws it: one quiet line that says work is
/// happening, and the capsules below it while the strip is open.
struct ToolStepsView: View {
    let calls: [ToolCallRow]
    let isExpanded: Bool
    /// Ring the failed capsules (the strip was opened from its folded line).
    let highlightsFailures: Bool
    let onToggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            ToolStepsLine(summary: ToolStepsSummary(calls), isExpanded: isExpanded, onToggle: onToggle)
            if isExpanded {
                ToolStrip(calls: calls, highlightsFailures: highlightsFailures)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "Working · 4 steps" with a spinner while a call runs, else a faint "4 steps"; failures
/// in the error tone and the edits' line counts after it, and a small chevron. A click
/// opens or folds the strip.
struct ToolStepsLine: View {
    static let height: CGFloat = 20

    let summary: ToolStepsSummary
    let isExpanded: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: Metrics.xs + 2) {
                if summary.isRunning {
                    ProgressView().controlSize(.mini).tint(Palette.accent)
                }
                Text(verbatim: summary.head)
                    .foregroundStyle(summary.isRunning ? Palette.textSecondary : Palette.textTertiary)
                if let failure = summary.failure {
                    separator
                    Text(verbatim: failure).foregroundStyle(Palette.danger)
                }
                if let edits = summary.editText {
                    separator
                    Text(verbatim: edits).font(Typography.numeric).foregroundStyle(Palette.textTertiary)
                }
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Palette.textTertiary)
            }
            .font(Typography.small)
            .lineLimit(1)
            .frame(height: Self.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isExpanded ? "Hide the steps" : "Show the steps")
        .accessibilityLabel(Text(verbatim: summary.text))
        .accessibilityValue(Text(verbatim: isExpanded ? "Expanded" : "Collapsed"))
    }

    private var separator: some View {
        Text(verbatim: "·").foregroundStyle(Palette.textTertiary)
    }
}

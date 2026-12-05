import MCProtocol
import SwiftUI

/// One plan step: done green with ✓, active blue with ●, pending quiet. The mark is
/// always there besides the colour, so colour is never the only signal.
struct NowStepChip: View {
    let step: PlanStep

    static let maxWidth: CGFloat = 220

    var body: some View {
        let style = Self.style(for: step.state)
        HStack(spacing: 5) {
            if let symbol = style.symbol {
                Image(systemName: symbol).font(.system(size: style.symbolSize, weight: .bold))
            }
            Text(verbatim: step.title)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(Typography.secondary.weight(style.weight))
        .foregroundStyle(style.foreground)
        .padding(.horizontal, Metrics.md)
        .padding(.vertical, 6)
        .background(style.background, in: Capsule())
        .frame(maxWidth: Self.maxWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .help(step.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: Self.accessibilityLabel(for: step)))
    }

    struct Style: Equatable {
        let symbol: String?
        let symbolSize: CGFloat
        let foreground: Color
        let background: Color
        let weight: Font.Weight
    }

    static func style(for state: PlanStep.State) -> Style {
        switch state {
        case .done:
            Style(symbol: "checkmark", symbolSize: 9, foreground: Palette.success, background: Palette.successSoft, weight: .medium)
        case .active:
            Style(symbol: "circle.fill", symbolSize: 6, foreground: Palette.accent, background: Palette.accentSoft, weight: .semibold)
        case .pending:
            Style(symbol: nil, symbolSize: 0, foreground: Palette.textTertiary, background: Palette.neutralSoft, weight: .regular)
        }
    }

    /// "Build, done", "Crawl, in progress", "Report, pending".
    static func accessibilityLabel(for step: PlanStep) -> String {
        let state = switch step.state {
        case .done: "done"
        case .active: "in progress"
        case .pending: "pending"
        }
        return step.title + ", " + state
    }
}

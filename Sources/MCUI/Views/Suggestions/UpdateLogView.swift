import SwiftUI

/// An update's log as it streams: plain monospaced text in a box of fixed height. Folded, it
/// shows the newest `tailLines` lines, bottom-aligned, so new output replaces old in place and
/// the row never grows. "Show all" opens the kept lines (`SuggestionLog.maxLines`) in a
/// scrolling box of the same height.
struct UpdateLogView: View {
    static let tailLines = 7
    static let lineHeight: CGFloat = 15
    static let height = CGFloat(tailLines) * lineHeight + 2 * Metrics.sm

    let lines: [String]
    let isRunning: Bool
    @State private var showsAll: Bool

    init(lines: [String], isRunning: Bool, showsAll: Bool = false) {
        self.lines = lines
        self.isRunning = isRunning
        _showsAll = State(initialValue: showsAll)
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: Metrics.xxs) {
            Group {
                if showsAll {
                    ScrollView {
                        column(lines)
                    }
                    .defaultScrollAnchor(.bottom)
                    .scrollIndicators(.automatic)
                } else {
                    column(Self.tail(lines, isRunning: isRunning))
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .clipped()
                }
            }
            .frame(height: Self.height)
            .frame(maxWidth: .infinity)
            .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous).strokeBorder(Palette.stroke, lineWidth: 1))
            if lines.count > Self.tailLines {
                Button(showsAll ? "Show less" : "Show all \(lines.count) lines", action: toggle)
                    .buttonStyle(.plain)
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
            }
        }
        .padding(.leading, 24)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(isRunning ? "Update log, running" : "Update log")
    }

    private func column(_ shown: [String]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.offset) { _, line in
                Text(verbatim: line.isEmpty ? " " : line)
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(height: Self.lineHeight, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .textSelection(.enabled)
        .padding(Metrics.sm)
    }

    /// The newest lines that fit; "Waiting for output…" before the first.
    static func tail(_ lines: [String], isRunning: Bool) -> [String] {
        lines.isEmpty && isRunning ? ["Waiting for output…"] : Array(lines.suffix(tailLines))
    }

    func toggle() {
        showsAll.toggle()
    }
}

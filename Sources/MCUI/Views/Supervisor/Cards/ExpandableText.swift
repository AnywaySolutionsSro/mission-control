import SwiftUI

/// A card's text payload in its well: drawn verbatim (never as Markdown) and never cut by
/// layout, so what is drawn is `gate.shownText` in full. A long text shows its collapsed
/// prefix and "Show all (N lines)"; the card's button stays disabled until that was used.
/// A text the sanitizer had to cut inside a Character says it can't be sent.
struct ExpandableText: View {
    let gate: FullTextGate
    let help: String
    let expand: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs + 2) {
            Text(verbatim: gate.shownText)
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(Metrics.sm + 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
                .help(help)
            if !gate.intact {
                Label(Self.notIntact, systemImage: "exclamationmark.triangle")
                    .font(Typography.small.weight(.semibold))
                    .foregroundStyle(Palette.danger)
                    .help("The supervisor's text held characters that can't be shown faithfully.")
            }
            if !gate.isOpen {
                Button(action: expand) {
                    Label(Self.showAllTitle(gate), systemImage: "chevron.down")
                        .font(Typography.small.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.accent)
                .help("Show the whole text. It must be read before it can be sent.")
            }
        }
    }

    static let notIntact = "Some characters were removed from this text, so it can't be sent."

    static func showAllTitle(_ gate: FullTextGate) -> String {
        "Show all (\(gate.lineCount) " + (gate.lineCount == 1 ? "line)" : "lines)")
    }
}

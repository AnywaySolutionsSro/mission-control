import SwiftUI

/// What happened to the session, between the turns: a thin centred line with hairlines.
struct NoticeRow: View {
    let text: String
    let at: Date

    var body: some View {
        HStack(spacing: Metrics.md) {
            hairline
            Text(verbatim: text)
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
                .help(BubbleText.timestamp(at))
            hairline
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: text))
    }

    private var hairline: some View {
        Rectangle().fill(Palette.stroke).frame(height: 1).frame(maxWidth: 120)
    }
}

import SwiftUI

/// "↓ Jump to latest", floating over the conversation while the user reads history (spec
/// §8a.5), with how many items arrived unseen. A click takes the list back to its newest
/// row and follows it again; so do End and ⌘↓ with the conversation focused
/// (`KeyIntent.jumpToLatest`), and the pill names them then (`keys`, from
/// `ShortcutCatalog`). In the composer those keys keep moving the caret. Nothing else ever
/// scrolls a reading user down.
struct JumpToLatestPill: View {
    let unseenCount: Int
    /// The keys' hint ("End ⌘↓"), while they work; nil hides it.
    var keys: String?
    let onJump: () -> Void

    var body: some View {
        Button(action: onJump) {
            HStack(spacing: Metrics.sm) {
                Text(verbatim: TailFollowLogic.pillTitle(unseen: unseenCount))
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.accent)
                if let keys {
                    Text(verbatim: keys)
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                }
            }
            .padding(.horizontal, Metrics.md + 2)
            .frame(height: Metrics.controlHeight)
            .flatLayer(Capsule(), fill: Palette.surface, stroke: Palette.strokeStrong)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: TailFollowLogic.pillAccessibilityLabel(unseen: unseenCount)))
    }
}

/// The pill docked on the conversation's bottom edge, just above the composer (SES1): it
/// sits on a band of the window's canvas that fades in above it, so it never draws over a
/// line of text; the lines under the band are hidden until the user scrolls on. An overlay,
/// so showing it never lays the conversation out again.
struct JumpToLatestDock: View {
    let pill: JumpToLatestPill

    /// The fade above the band.
    static let fade: CGFloat = Metrics.md

    var body: some View {
        pill
            .padding(.top, Self.fade)
            .padding(.bottom, Metrics.xs)
            .frame(maxWidth: .infinity)
            .background {
                VStack(spacing: 0) {
                    LinearGradient(colors: [Palette.canvas.opacity(0), Palette.canvas], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.fade)
                    Palette.canvas
                }
                .allowsHitTesting(false)
            }
    }
}

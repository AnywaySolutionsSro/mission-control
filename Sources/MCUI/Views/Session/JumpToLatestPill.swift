import SwiftUI

/// "↓ Latest" or "↓ N new", floating over the conversation while the user reads history
/// (spec §8a.5). A click takes the list back to its newest row and follows it again; so do
/// End and ⌘↓ with the conversation focused (`KeyIntent.jumpToLatest`, in
/// `ShortcutCatalog`). In the composer those keys keep moving the caret. Nothing else ever
/// scrolls a reading user down.
struct JumpToLatestPill: View {
    let unseenCount: Int
    let onJump: () -> Void

    var body: some View {
        Button(action: onJump) {
            Text(verbatim: TailFollowLogic.pillTitle(unseen: unseenCount))
                .font(Typography.bodyEmphasis)
                .foregroundStyle(Palette.accent)
                .padding(.horizontal, Metrics.md + 2)
                .frame(height: Metrics.controlHeight)
                .flatLayer(Capsule(), fill: Palette.surface, stroke: Palette.strokeStrong)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: TailFollowLogic.pillAccessibilityLabel(unseen: unseenCount)))
        .padding(.bottom, Metrics.md)
    }
}

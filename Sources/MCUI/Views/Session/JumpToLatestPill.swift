import SwiftUI

/// "↓ Latest" or "↓ N new", floating over the conversation while the user reads history
/// (spec §8a.5). A click, End or ⌘↓ takes the list back to its newest row and follows it
/// again. Nothing else ever scrolls a reading user down.
struct JumpToLatestPill: View {
    /// End and ⌘↓, while the pill is shown.
    static let keys: [KeyboardShortcut] = [
        KeyboardShortcut(.end, modifiers: []),
        KeyboardShortcut(.downArrow, modifiers: .command),
    ]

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
        .keyboardShortcut(Self.keys[0])
        .background { secondKey }
        .accessibilityLabel(Text(verbatim: TailFollowLogic.pillAccessibilityLabel(unseen: unseenCount)))
        .padding(.bottom, Metrics.md)
    }

    /// A button has one shortcut: ⌘↓ gets its own, unseen and out of VoiceOver's way.
    private var secondKey: some View {
        Button(action: onJump) { EmptyView() }
            .keyboardShortcut(Self.keys[1])
            .buttonStyle(.plain)
            .opacity(0)
            .accessibilityHidden(true)
    }
}

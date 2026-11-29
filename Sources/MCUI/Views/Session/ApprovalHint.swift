import SwiftUI

/// Above an approval card that waits while the keyboard is elsewhere (the user was typing
/// when it arrived): the key that moves focus to it. The key is the catalog's, so the hint
/// names what the router does.
struct ApprovalHint: View {
    /// "⌘↩"; nil (no such shortcut) draws nothing.
    static var key: String? { ShortcutCatalog.hint(for: .jumpToApproval) }
    static let title = "to review"

    static var accessibilityLabel: String {
        "Press Command Return to review this approval"
    }

    var body: some View {
        if let key = Self.key {
            HStack(spacing: Metrics.xs + 2) {
                KeyCap(label: key)
                Text(verbatim: Self.title)
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
            }
            .padding(.horizontal, Metrics.sm)
            .padding(.vertical, Metrics.xxs)
            .background(Palette.neutralSoft, in: Capsule())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: Self.accessibilityLabel))
        }
    }
}

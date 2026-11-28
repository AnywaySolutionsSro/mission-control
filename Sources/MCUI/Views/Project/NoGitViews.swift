import SwiftUI

/// "no git": a project folder that is not a git repository (W4-ROOTS).
struct NoGitTag: View {
    var body: some View {
        Chip(text: "no git", tone: .neutral, symbol: "minus.circle")
            .fixedSize()
            .help(NoGitCard.reason)
    }
}

/// In place of the Git card on a project page whose folder has no git.
struct NoGitCard: View {
    static let reason = "Not a git repository: the Git panel, Review changes and separate worktrees need one."

    var body: some View {
        HStack(spacing: Metrics.sm) {
            NoGitTag()
            Text(verbatim: Self.reason)
                .font(Typography.small)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.md)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
    }
}

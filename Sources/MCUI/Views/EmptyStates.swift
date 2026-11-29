import SwiftUI

/// A calm, centred empty state.
struct EmptyStateView: View {
    let symbol: String
    let title: String
    let message: String
    /// An optional pill under the message ("Open terminal").
    var action: EmptyStateAction?

    var body: some View {
        VStack(spacing: Metrics.md) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(Palette.textTertiary)
                .frame(width: 72, height: 72)
                .background(Palette.neutralSoft, in: Circle())
                .overlay(Circle().strokeBorder(Palette.stroke, lineWidth: 1))
            Text(verbatim: title)
                .font(Typography.headline)
                .foregroundStyle(Palette.textPrimary)
            Text(verbatim: message)
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            if let action {
                Button(action: action.perform) {
                    PillLabel(title: action.title, symbol: action.symbol, key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .padding(.top, Metrics.xs)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// An empty state's one way forward.
struct EmptyStateAction {
    let title: String
    let symbol: String?
    let perform: () -> Void
}

@MainActor
enum EmptyStates {
    static let allClear = EmptyStateView(
        symbol: "checkmark",
        title: "All clear",
        message: "Nothing is waiting on you. Your sessions keep working, and anything that needs you lands here."
    )

    static let noMatches = EmptyStateView(
        symbol: "magnifyingglass",
        title: "No matches",
        message: "Nothing matches your search. Press Escape to clear it."
    )

    static let noSessions = EmptyStateView(
        symbol: "square.stack.3d.up",
        title: "No sessions yet",
        message: "Start one with New session (⌘N). It runs on the host, in its own tmux window."
    )

    static let pickSession = EmptyStateView(
        symbol: "macwindow",
        title: "Pick a session",
        message: "Choose a session to watch it live, send it text or interrupt it. j and k move."
    )

    static let nothingDecided = EmptyStateView(
        symbol: "checkmark.seal",
        title: "Nothing decided for you yet",
        message: "When a rule decides a request, or one expires unanswered, it shows up here with the reason. What you decide yourself is not listed."
    )
}

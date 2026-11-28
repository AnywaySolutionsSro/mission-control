import MCProtocol
import SwiftUI

/// Red, above the conversation, when the agent's sign-in ended: "Claude needs you to sign
/// in" and the Sign in button that starts the remote-friendly sign-in.
struct NeedsLoginBanner: View {
    let agent: AgentKind
    let onSignIn: () -> Void

    static func title(for agent: AgentKind) -> String {
        AgentBadge.style(for: agent).label + " needs you to sign in"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
        HStack(spacing: Metrics.md) {
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Palette.danger)
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                Text(verbatim: Self.title(for: agent))
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: "Its sign-in ended. Sign in again from here; the session picks it up.")
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(2)
            }
            Spacer(minLength: Metrics.md)
            Button(action: onSignIn) {
                PillLabel(title: "Sign in", symbol: "person.badge.key.fill", key: nil)
            }
            .buttonStyle(PillStyle(kind: .deny))
            .fixedSize()
        }
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.md)
        .background(Palette.dangerSoft, in: shape)
        .overlay(shape.strokeBorder(Palette.danger.opacity(0.45), lineWidth: 1))
        .accessibilityElement(children: .contain)
    }
}

/// The header's Restart: shown when a newer build of the agent is installed, with what a
/// restart does; "Restarting…" while the host restarts it.
struct RestartAction: View {
    let lifecycle: SessionLifecycleModel
    let onRestart: () -> Void

    static let explanation = "A newer build is installed. Restart to use it — the conversation is kept."

    var body: some View {
        if lifecycle.isBusy {
            HStack(spacing: Metrics.xs + 2) {
                ProgressView().controlSize(.mini)
                Text(verbatim: "Restarting…")
                    .font(Typography.secondary.weight(.medium))
                    .foregroundStyle(Palette.textSecondary)
            }
            .fixedSize()
        } else if lifecycle.restartAvailable {
            Button(action: onRestart) {
                PillLabel(title: "Restart", symbol: "arrow.clockwise", key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .disabled(!lifecycle.isSettled)
            .help(lifecycle.isSettled ? Self.explanation : "Available when the session is idle. " + Self.explanation)
            .accessibilityHint(Self.explanation)
        }
    }
}

import MCProtocol
import SwiftUI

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

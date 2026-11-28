import MCProtocol
import SwiftUI

/// The actions waiting for the link, under the connection banner: one chip each, "Will
/// send when reconnected", each with a button to take it back.
struct QueuedActionsView: View {
    let model: AppModel

    var body: some View {
        if !model.queuedActions.isEmpty {
            VStack(spacing: Metrics.xs) {
                ForEach(model.queuedActions) { action in
                    QueuedActionChip(model: model, action: action)
                }
            }
            .padding(.top, Metrics.sm)
        }
    }
}

/// Next to a card's buttons while the host is unreachable: deciding is paused (the link
/// failed for good) or queued (it is coming back).
struct OfflineDecisionChip: View {
    let canDecide: Bool
    let isQueueing: Bool

    var body: some View {
        if !canDecide {
            Chip(text: "offline · decisions paused", tone: .neutral, symbol: "wifi.slash")
        } else if isQueueing {
            Chip(text: "offline · sent when reconnected", tone: .neutral, symbol: "clock.arrow.circlepath")
        }
    }
}

struct QueuedActionChip: View {
    let model: AppModel
    let action: QueuedAction

    func cancel() {
        model.cancelQueued(action.id)
    }

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Palette.accent)
            Text(verbatim: action.label)
                .font(Typography.bodyEmphasis)
                .foregroundStyle(Palette.textPrimary)
                .truncationMode(.tail)
            Text("Will send when reconnected")
                .font(Typography.small)
                .foregroundStyle(Palette.textSecondary)
            Button(action: cancel) {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Palette.textTertiary)
            .help("Don’t send")
            .accessibilityLabel("Don’t send")
        }
        .lineLimit(1)
        .padding(.horizontal, Metrics.lg)
        .frame(height: Metrics.pillHeight)
        .background(Layers.panel, in: Capsule())
        .flatLayer(Capsule(), fill: Palette.accentSoft, stroke: Palette.accent.opacity(0.35))
        .frame(maxWidth: 640)
    }
}

import SwiftUI

/// Words of a queued message.
enum QueuedText {
    /// The bubble's text and caption are drawn at this opacity: not delivered yet.
    static let dimmed: Double = 0.55

    static func caption(agentName: String) -> String {
        "Queued — \(agentName) will read it after the current step"
    }

    static let stale = "May not have been received"

    static let sendNow = "Send now"
    static let sendNowKey = "⌃↩"
    static let sendNowHelp = "Sends every queued message now, without waiting for the current step"

    static func accessibilityLabel(_ text: String, stale: Bool, agentName: String) -> String {
        (stale ? Self.stale : "Queued") + ", not yet read by \(agentName): \(text)"
    }
}

/// A message sent to the agent that its conversation does not show yet: the user's bubble,
/// dimmed, with a clock and what is known about it. After five minutes unmatched it says
/// it may not have been received and offers the terminal, where the truth is. While Claude
/// works, a fresh one offers "Send now" (Claude sends all its queued messages at once).
struct QueuedBubble: View {
    let message: QueuedBubbleModel
    let agentName: String
    var onSendNow: (() -> Void)?
    let onOpenTerminal: () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: Metrics.xs) {
            BubbleColumn(fraction: BubbleText.userWidthFraction, alignment: .trailing) {
                Text(verbatim: message.text)
                    .font(Typography.body)
                    .lineSpacing(BubbleText.lineSpacing)
                    .foregroundStyle(Palette.textPrimary.opacity(QueuedText.dimmed))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, BubbleText.horizontalPadding)
                    .padding(.vertical, BubbleText.verticalPadding)
                    .flatLayer(BubbleShape.user(), fill: Palette.neutralSoft, stroke: Palette.strokeStrong)
                    .help(BubbleText.timestamp(message.queuedAt))
            }
            caption
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: QueuedText.accessibilityLabel(
            message.text, stale: message.isStale, agentName: agentName)))
    }

    private var caption: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: message.isStale ? "exclamationmark.circle" : "clock")
                .font(.system(size: 11, weight: .semibold))
            Text(verbatim: message.isStale ? QueuedText.stale : QueuedText.caption(agentName: agentName))
                .font(Typography.small)
            if let onSendNow, !message.isStale {
                Button(action: onSendNow) {
                    PillLabel(title: QueuedText.sendNow, symbol: "paperplane", key: QueuedText.sendNowKey)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .fixedSize()
                .help(QueuedText.sendNowHelp)
            }
            if message.isStale {
                Button(action: onOpenTerminal) {
                    PillLabel(title: "Open terminal", symbol: "terminal", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .fixedSize()
            }
        }
        .foregroundStyle(message.isStale ? Palette.warning : Palette.textSecondary)
        // Room for the pill's outline at the column's edge.
        .padding(.trailing, 1)
    }
}

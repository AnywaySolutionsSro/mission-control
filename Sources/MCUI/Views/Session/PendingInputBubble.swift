import MCProtocol
import SwiftUI

/// What a pending message's buttons do, by the message's `clientId`.
struct PendingInputActions {
    let takeBack: (UUID) -> Void
    let sendAgain: (UUID) -> Void
}

/// Words of a pending message.
enum PendingInputText {
    /// The bubble's text is drawn at this opacity: not in the conversation yet.
    static let dimmed: Double = 0.55

    /// The line under the bubble; nil while it was only just sent.
    static func status(for phase: PendingPhase, agentName: String) -> String? {
        switch phase {
        case .fresh: nil
        case .sending: "Sending…"
        case .unconfirmed: "Not confirmed"
        case .queued: "\(agentName) reads it after the current step"
        case .delivered: "Delivered into the current step"
        case .dropped: "Not delivered: the turn was stopped"
        case .uncertain: "May not have been sent: check the conversation"
        case .unproven: "Not sent: it needs Touch ID on this Mac"
        case .takingBack: "Taking back…"
        }
    }

    static func symbol(for phase: PendingPhase) -> String {
        switch phase {
        case .fresh, .sending: "arrow.up.circle"
        case .queued, .takingBack: "clock"
        case .delivered: "checkmark.circle"
        case .dropped, .unconfirmed, .uncertain, .unproven: "exclamationmark.circle"
        }
    }

    /// The chip's one button, if it has one now.
    static func action(for chip: PendingChip) -> String? {
        switch chip.phase {
        case .queued: "Take back"
        case .dropped, .unconfirmed, .uncertain, .unproven: chip.offersSendAgain ? "Send again" : nil
        case .fresh, .sending, .delivered, .takingBack: nil
        }
    }

    /// A phase that wants the user's eye: the message may not be in the turn.
    static func isWarning(_ phase: PendingPhase) -> Bool {
        phase == .dropped || phase == .unconfirmed || phase == .uncertain || phase == .unproven
    }
}

/// A message sent into the session that its conversation does not show yet: the user's
/// bubble, dimmed, and one line on what became of it, with "Take back" while the agent
/// holds it and "Send again" once an interrupt dropped it or it went unconfirmed.
struct PendingInputBubble: View {
    let chip: PendingChip
    let agentName: String
    let actions: PendingInputActions?

    var body: some View {
        VStack(alignment: .trailing, spacing: Metrics.xs) {
            BubbleColumn(fraction: BubbleText.userWidthFraction, alignment: .trailing) {
                Text(verbatim: TimelineText.user(chip.input.text))
                    .font(Typography.body)
                    .lineSpacing(BubbleText.lineSpacing)
                    .foregroundStyle(Palette.textPrimary.opacity(PendingInputText.dimmed))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, BubbleText.horizontalPadding)
                    .padding(.vertical, BubbleText.verticalPadding)
                    .flatLayer(BubbleShape.user(), fill: Palette.neutralSoft, stroke: Palette.strokeStrong)
                    .help(BubbleText.timestamp(chip.input.sentAt))
            }
            if let status {
                caption(status)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: (status.map { $0 + ": " } ?? "") + chip.input.text))
    }

    private var status: String? {
        PendingInputText.status(for: chip.phase, agentName: agentName)
    }

    private func caption(_ status: String) -> some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: PendingInputText.symbol(for: chip.phase))
                .font(.system(size: 11, weight: .semibold))
            Text(verbatim: status).font(Typography.small)
            if actions != nil, let title = PendingInputText.action(for: chip) {
                Button(action: act) {
                    PillLabel(title: title, symbol: chip.phase == .queued ? "arrow.uturn.backward" : "arrow.clockwise", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .fixedSize()
            }
        }
        .foregroundStyle(PendingInputText.isWarning(chip.phase) ? Palette.warning : Palette.textSecondary)
        // Room for the pill's outline at the column's edge.
        .padding(.trailing, 1)
    }

    /// The button: "Take back" while the agent holds it, otherwise "Send again".
    func act() {
        guard let actions, PendingInputText.action(for: chip) != nil else { return }
        if chip.phase == .queued {
            actions.takeBack(chip.input.id)
        } else {
            actions.sendAgain(chip.input.id)
        }
    }
}

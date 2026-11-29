import MCProtocol
import SwiftUI

/// The link's quiet sign (spec §7a row 3): a small capsule over the top of the content, so
/// it never moves what is under it. It appears a second into a drop
/// (`AppModel.reconnectChip`), says "Syncing…" while held messages wait for the catch-up,
/// and goes, without a word, once the link is back and caught up.
struct ReconnectChipView: View {
    let chip: ReconnectChip?

    static let text = "Reconnecting…"
    static let syncingText = "Syncing…"
    static let help = "The Studio is out of reach. Keep typing: messages wait and go in order once it is back."
    static let syncingHelp = "The Studio is back. Waiting messages go as soon as it has sent its state."

    static func text(for chip: ReconnectChip) -> String {
        chip == .syncing ? syncingText : text
    }

    var body: some View {
        if let chip {
            HStack(spacing: Metrics.sm) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 10, weight: .semibold))
                Text(verbatim: Self.text(for: chip))
                    .font(Typography.small)
            }
            .foregroundStyle(Palette.textSecondary)
            .lineLimit(1)
            .padding(.horizontal, Metrics.md)
            .frame(height: Metrics.pillHeight - 4)
            .background(Layers.panel, in: Capsule())
            .flatLayer(Capsule(), fill: Palette.neutralSoft, stroke: Palette.strokeStrong)
            .padding(.top, Metrics.sm)
            .help(chip == .syncing ? Self.syncingHelp : Self.help)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text(verbatim: Self.text(for: chip)))
            .allowsHitTesting(false)
        }
    }
}

/// The messages the composer holds while the Studio is unreachable, above it, oldest first:
/// each one line, "Waiting for the Studio", and Cancel, which puts it back in the composer.
struct HeldSendsView: View {
    let sends: [HeldSend]
    let onCancel: (UUID) -> Void

    static let status = "Waiting for the Studio"

    var body: some View {
        if !sends.isEmpty {
            VStack(alignment: .trailing, spacing: Metrics.xs) {
                ForEach(sends) { send in
                    HeldSendRow(send: send, onCancel: onCancel)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(verbatim: Self.status))
        }
    }
}

/// One held message.
struct HeldSendRow: View {
    let send: HeldSend
    let onCancel: (UUID) -> Void

    func cancel() {
        onCancel(send.id)
    }

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: "clock")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Palette.textSecondary)
            Text(verbatim: CardText.plain(send.text, maxLength: AppModel.Limits.summary))
                .font(Typography.body)
                .foregroundStyle(Palette.textPrimary.opacity(PendingInputText.dimmed))
                .truncationMode(.tail)
            Text(verbatim: HeldSendsView.status)
                .font(Typography.small)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize()
            Button(action: cancel) {
                PillLabel(title: "Cancel", symbol: "xmark", key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .fixedSize()
            .help("Don’t send it; put it back in the composer")
        }
        .lineLimit(1)
        .padding(.leading, Metrics.lg)
        .padding(.trailing, Metrics.xs)
        .padding(.vertical, Metrics.xxs)
        .flatLayer(Capsule(), fill: Palette.neutralSoft, stroke: Palette.strokeStrong)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: HeldSendsView.status + ": " + CardText.plain(send.text, maxLength: AppModel.Limits.summary)))
    }
}

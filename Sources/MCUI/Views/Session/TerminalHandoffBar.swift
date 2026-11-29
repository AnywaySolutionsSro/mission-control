import MCProtocol
import SwiftUI

/// The composer's place while the conversation is open in a terminal (spec §6.9): the
/// terminal has the keyboard, and ⌘T or the button hands it back to Octopod.
struct TerminalHandoffBar: View {
    static let title = "This conversation is open in a terminal"
    static let message = "Work in it there. Return to Octopod to carry on here; the conversation is kept."
    static let returnTitle = "Return to Octopod"

    let agent: AgentKind
    let onReturn: () -> Void

    var body: some View {
        HStack(spacing: Metrics.md) {
            Image(systemName: "terminal")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Palette.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                Text(verbatim: Self.title)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: Self.message)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Metrics.md)
            Button(action: onReturn) {
                PillLabel(title: Self.returnTitle, symbol: "arrow.uturn.backward", key: "⌘T")
            }
            .buttonStyle(PillStyle(kind: .primary))
            // The terminal keeps the keyboard; ⌘T is the way out (spec §8a.4 rule 6).
            .focusable(false)
            .fixedSize()
        }
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.md)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous), fill: Layers.rail)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: Self.title))
    }
}

/// Above the composer when "Open in terminal" would stop a running turn: it asks first.
/// ⌘T again or the button confirms; Cancel keeps the session here.
struct OpenInTerminalConfirmBar: View {
    static let title = "Interrupt and open in a terminal?"
    static let message = "The agent is working. Opening the terminal stops its current step; the conversation is kept."
    static let confirmTitle = "Interrupt and open"

    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: Metrics.md) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Palette.warning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                Text(verbatim: Self.title)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: Self.message)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Metrics.md)
            Button(action: onCancel) {
                PillLabel(title: "Cancel", symbol: nil, key: nil)
            }
            .buttonStyle(PillStyle(kind: .quiet))
            .fixedSize()
            Button(action: onConfirm) {
                PillLabel(title: Self.confirmTitle, symbol: "terminal", key: "⌘T")
            }
            .buttonStyle(PillStyle(kind: .deny))
            .fixedSize()
        }
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.md)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous), fill: Layers.rail)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: Self.title))
    }
}

/// "Rewind files to here": the dry run's answer, and the yes that rewinds the files.
struct RewindConfirmBar: View {
    static let title = "Rewind files to this message?"
    static let checking = "Checking what would change…"

    let request: RewindRequest
    let onConfirm: () -> Void
    let onCancel: () -> Void

    static func summary(_ preview: RewindRequest.Preview) -> String {
        let count = preview.files.count + preview.moreFiles
        let files = count == 1 ? "1 file" : "\(count) files"
        return "\(files) go back · +\(preview.added) −\(preview.removed) lines. The conversation stays."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            HStack(spacing: Metrics.md) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Palette.warning)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Metrics.xxs) {
                    Text(verbatim: Self.title)
                        .font(Typography.bodyEmphasis)
                        .foregroundStyle(Palette.textPrimary)
                    Text(verbatim: request.preview.map(Self.summary) ?? Self.checking)
                        .font(Typography.secondary)
                        .foregroundStyle(Palette.textSecondary)
                }
                Spacer(minLength: Metrics.md)
                Button(action: onCancel) {
                    PillLabel(title: "Cancel", symbol: nil, key: nil)
                }
                .buttonStyle(PillStyle(kind: .quiet))
                .fixedSize()
                Button(action: onConfirm) {
                    PillLabel(title: "Rewind files", symbol: nil, key: nil)
                }
                .buttonStyle(PillStyle(kind: .deny))
                .disabled(request.preview == nil)
                .fixedSize()
            }
            if let preview = request.preview, !preview.files.isEmpty {
                Text(verbatim: (preview.files + (preview.moreFiles > 0 ? ["and \(preview.moreFiles) more"] : []))
                    .joined(separator: "\n"))
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(8)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.md)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous), fill: Layers.rail)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: Self.title))
    }
}

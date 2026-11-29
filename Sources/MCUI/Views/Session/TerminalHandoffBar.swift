import MCProtocol
import SwiftUI

/// The composer's place while the conversation is open in a terminal (spec §6.9): the
/// terminal has the keyboard, and ⌘T or the button hands it back to Octopod.
struct TerminalHandoffBar: View {
    static let title = "This conversation is open in a terminal"
    static let message = "Work in it there. Return to Octopod to carry on here; the conversation is kept."
    static let returnTitle = "Return to Octopod"

    let agent: AgentKind
    /// The return is on its way: the button waits for the host.
    var isReturning = false
    let onReturn: () -> Void

    static let returningTitle = "Returning…"

    /// The button's title and key: "Returning…" with no key while the return is on its way.
    static func returnButton(isReturning: Bool) -> (title: String, key: String?) {
        isReturning ? (returningTitle, nil) : (returnTitle, "⌘T")
    }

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
                let button = Self.returnButton(isReturning: isReturning)
                PillLabel(title: button.title, symbol: "arrow.uturn.backward", key: button.key)
            }
            .buttonStyle(PillStyle(kind: .primary))
            .disabled(isReturning)
            // The terminal keeps the keyboard; ⌘T is the way out (spec §8a.4 rule 6).
            .focusable(false)
            .fixedSize()
        }
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.md)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous), fill: Layers.rail)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: Self.title))
        .arrives(.banner)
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
                PillLabel(title: "Cancel", symbol: nil, key: "esc")
            }
            .buttonStyle(PillStyle(kind: .quiet))
            .keyboardShortcut(.cancelAction)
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
        .arrives(.banner)
    }
}

/// A rewind's question, under the message it goes back to: the dry run's answer and the
/// yes that rewinds the files, or "Rewind the conversation?". Escape is Cancel.
struct RewindConfirmBar: View {
    static let checking = "Checking what would change…"
    static let conversationMessage = "Everything after it is forgotten. The files stay as they are."

    let request: RewindRequest
    let onConfirm: () -> Void
    let onCancel: () -> Void

    static func title(_ request: RewindRequest) -> String {
        let message = request.excerpt.isEmpty ? "this message" : "“" + request.excerpt + "”"
        switch request.kind {
        case .files: return "Rewind files to " + message + "?"
        case .conversation: return "Rewind the conversation to " + message + "?"
        }
    }

    static func summary(_ preview: RewindRequest.Preview) -> String {
        let count = preview.files.count + preview.moreFiles
        let files = count == 1 ? "1 file goes" : "\(count) files go"
        return "\(files) back · +\(preview.added) −\(preview.removed) lines. The conversation stays."
    }

    static func detail(_ request: RewindRequest) -> String {
        switch request.phase {
        case .checking: checking
        case .preview(let preview): summary(preview)
        case .confirming: conversationMessage
        case .failed(let reason): reason
        }
    }

    static func confirmTitle(_ kind: RewindRequest.Kind) -> String {
        kind == .files ? "Rewind files" : "Rewind conversation"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            HStack(spacing: Metrics.md) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Palette.warning)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Metrics.xxs) {
                    Text(verbatim: Self.title(request))
                        .font(Typography.bodyEmphasis)
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(verbatim: Self.detail(request))
                        .font(Typography.secondary)
                        .foregroundStyle(Palette.textSecondary)
                }
                Spacer(minLength: Metrics.md)
                Button(action: onCancel) {
                    PillLabel(title: "Cancel", symbol: nil, key: "esc")
                }
                .buttonStyle(PillStyle(kind: .quiet))
                .keyboardShortcut(.cancelAction)
                .fixedSize()
                Button(action: onConfirm) {
                    PillLabel(title: Self.confirmTitle(request.kind), symbol: nil, key: nil)
                }
                .buttonStyle(PillStyle(kind: .deny))
                .disabled(!request.canConfirm)
                .fixedSize()
            }
            if case .preview(let preview) = request.phase, !preview.files.isEmpty {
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
        .accessibilityLabel(Text(verbatim: Self.title(request)))
    }
}

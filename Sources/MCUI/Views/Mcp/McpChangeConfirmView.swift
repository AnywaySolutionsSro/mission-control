import MCProtocol
import SwiftUI

/// Exactly what a change runs on the Studio, in order, with every secret value masked, and
/// the folder it runs in. Only Run sends the host's single-use token (signed from a laptop).
struct McpChangeConfirmView: View {
    let mcp: McpServersModel
    let preview: McpChangePreview
    let isRunning: Bool

    static let expiryNote = "This confirmation works once, within five minutes of the preview."

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            Text(verbatim: Self.title(preview.change)).font(Typography.headline).foregroundStyle(Palette.textPrimary)
            Text(verbatim: Self.explanation(preview))
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            SectionLabel(title: "Runs on the Studio in")
            Text(verbatim: CardText.plain(preview.directory, maxLength: AppModel.Limits.summary))
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(2)
                .truncationMode(.head)
            ScrollView {
                VStack(alignment: .leading, spacing: Metrics.sm) {
                    ForEach(Array(Self.lines(preview).enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line)
                            .font(Typography.mono)
                            .foregroundStyle(Palette.textPrimary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let input = preview.input {
                        SectionLabel(title: "Given on its input")
                        Text(verbatim: CardText.plain(input, maxLength: 4_000))
                            .font(Typography.monoSmall)
                            .foregroundStyle(Palette.textPrimary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(Metrics.md)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
            SettingsNote(symbol: "clock", text: Self.expiryNote)
            HStack(spacing: Metrics.sm) {
                if isRunning {
                    ProgressView().controlSize(.small)
                    Text(verbatim: "Running…").font(Typography.small).foregroundStyle(Palette.textSecondary)
                }
                Spacer()
                Button(action: mcp.cancel) { PillLabel(title: "Cancel", symbol: nil, key: "esc") }
                    .buttonStyle(PillStyle(kind: .quiet))
                    .keyboardShortcut(.cancelAction)
                    .disabled(isRunning)
                Button(action: mcp.confirm) {
                    PillLabel(title: "Run", symbol: "checkmark", key: AssistantKeys.hint(for: .confirm, in: .mcpServers))
                }
                .buttonStyle(PillStyle(kind: Self.isRemoval(preview.change) ? .deny : .primary))
                .keyboardShortcut(AssistantKeys.keyboardShortcut(for: .confirm, in: .mcpServers))
                .disabled(isRunning)
                .fixedSize()
            }
        }
    }

    /// Each command as one line, cleaned for display.
    static func lines(_ preview: McpChangePreview) -> [String] {
        preview.displayLines.prefix(4).map { CardText.plain($0, maxLength: 4_000) }
    }

    static func isRemoval(_ change: McpChange) -> Bool {
        if case .remove = change { true } else { false }
    }

    static func title(_ change: McpChange) -> String {
        switch change {
        case .add(let spec): "Add " + spec.name
        case .replace(let name, _, _): "Save " + name
        case .remove(let name, _): "Remove " + name
        }
    }

    static func explanation(_ preview: McpChangePreview) -> String {
        let cli = preview.agent == .codex ? "Codex’s own CLI" : "Claude Code’s own CLI"
        let secrets = "Secret values are shown as " + McpCommandText.mask + "; the Studio passes them as typed."
        switch preview.change {
        case .remove: return "Octopod runs " + cli + " to remove the server. New sessions won’t start it."
        case .add, .replace: return "Octopod runs " + cli + " to write the server. " + secrets
        }
    }
}

import MCProtocol
import SwiftUI

/// Exactly what a change runs on the Studio, in order, with every secret value masked, and
/// the folder it runs in. Only Run sends the host's single-use token (signed from a laptop).
struct McpChangeConfirmView: View {
    let mcp: McpServersModel
    let preview: McpChangePreview
    let isRunning: Bool
    /// The server an edit started from, for the before and after.
    var before: McpServerEntry?

    static let expiryNote = "This confirmation works once, within five minutes of the preview."
    static let notShownNote = "Part of these commands can't be shown in full, so Octopod won't run them. Shorten what you entered."
    /// The most a line is shown with; a longer one is not run.
    static let maxShown = 8_000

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
            if let before, case .replace(_, _, let spec) = preview.change {
                SectionLabel(title: "Before")
                Text(verbatim: McpServerEntryRow.target(before)).font(Typography.monoSmall).foregroundStyle(Palette.textSecondary)
                SectionLabel(title: "After")
                Text(verbatim: Self.target(spec)).font(Typography.monoSmall).foregroundStyle(Palette.textPrimary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Metrics.sm) {
                    ForEach(Array(Self.shown(preview).lines.enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line)
                            .font(Typography.mono)
                            .foregroundStyle(Palette.textPrimary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let input = Self.shown(preview).input {
                        SectionLabel(title: "Given on its input")
                        Text(verbatim: input)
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
            if Self.passesValuesOnCommandLine(preview) {
                SettingsNote(symbol: "exclamationmark.triangle", text: McpServerFormView.codexEnvNote)
            }
            if !Self.shown(preview).complete {
                SettingsNote(symbol: "exclamationmark.triangle", text: Self.notShownNote)
            }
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
                .buttonStyle(PillStyle(kind: Self.runKind(preview.change)))
                .keyboardShortcut(AssistantKeys.keyboardShortcut(for: .confirm, in: .mcpServers))
                .disabled(isRunning || !Self.shown(preview).complete)
                .fixedSize()
            }
        }
    }

    /// The commands and the input as shown, and whether that is all of them exactly: a line
    /// that cleaning or the cap would change makes it incomplete, and then nothing runs.
    static func shown(_ preview: McpChangePreview) -> (lines: [String], input: String?, complete: Bool) {
        let raw = preview.displayLines + (preview.input.map { [$0] } ?? [])
        let cleaned = raw.map { TextSanitizer.plain($0, maxLength: maxShown) }
        let lines = Array(cleaned.prefix(preview.displayLines.count))
        return (lines, preview.input == nil ? nil : cleaned.last, cleaned == raw)
    }

    /// Codex takes a program server's variables as arguments.
    static func passesValuesOnCommandLine(_ preview: McpChangePreview) -> Bool {
        guard preview.agent == .codex else { return false }
        switch preview.change {
        case .add(let spec), .replace(_, _, let spec): return spec.transport == .stdio && !spec.env.isEmpty
        case .remove: return false
        }
    }

    /// What a server runs or reaches, as the list shows it.
    static func target(_ spec: McpServerSpec) -> String {
        McpServerEntryRow.target(McpServerEntry(
            name: spec.name, scope: spec.scope, transport: spec.transport, command: spec.command, args: spec.args, url: spec.url, state: .unknown))
    }

    /// Run is red for a removal.
    static func runKind(_ change: McpChange) -> PillStyle.Kind {
        isRemoval(change) ? .deny : .primary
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

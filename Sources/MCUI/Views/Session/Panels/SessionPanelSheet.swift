import MCProtocol
import SwiftUI

/// One of the session's panels as a sheet: its last known content at once, "Updating…"
/// while the agent is asked again. Done or Esc closes it, and focus goes back where it was.
struct SessionPanelSheet: View {
    static let size = CGSize(width: 560, height: 460)
    static let asking = "Asking the agent…"
    static let updating = "Updating…"
    static let empty = "Nothing to show."
    static let unsupported = "The agent answered with something this version of Octopod can't show."

    let panel: SessionPanel
    let state: PanelState
    let agent: AgentKind
    let onSignIn: (String) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            header
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(Metrics.lg)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .background(Palette.canvas)
    }

    private var header: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: panel.symbol).foregroundStyle(Palette.textSecondary).accessibilityHidden(true)
            Text(verbatim: panel.title).font(Typography.title).foregroundStyle(Palette.textPrimary)
            if state.isRefreshing, state.content != nil {
                ProgressView().controlSize(.mini)
                Text(verbatim: Self.updating).font(Typography.small).foregroundStyle(Palette.textTertiary)
            }
            Spacer()
            Button(action: onClose) {
                PillLabel(title: "Done", symbol: nil, key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder private var content: some View {
        switch state.content {
        case nil:
            placeholder(state.isRefreshing ? Self.asking : Self.empty, busy: state.isRefreshing)
        case .servers(let servers):
            McpPanel(servers: servers, agent: agent, signInURL: state.signInURL, onSignIn: onSignIn)
        case .text(let text):
            ScrollView {
                Text(verbatim: text.isEmpty ? Self.empty : text)
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .table(let title, let rows):
            PanelTable(title: title, rows: rows)
        case .done:
            placeholder(Self.empty, busy: false)
        case .unsupported:
            placeholder(Self.unsupported, busy: false)
        }
    }

    private func placeholder(_ text: String, busy: Bool) -> some View {
        HStack(spacing: Metrics.sm) {
            if busy {
                ProgressView().controlSize(.small)
            }
            Text(verbatim: text).font(Typography.secondary).foregroundStyle(Palette.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A table the agent reported (rules, hooks, memory files, usage): one line per row, cells
/// side by side. Every cell was sanitized and bounded when it arrived (`PanelContent.of`).
struct PanelTable: View {
    let title: String
    let rows: [[String]]

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            if !title.isEmpty {
                SectionLabel(title: title)
            }
            if rows.isEmpty {
                Text(verbatim: SessionPanelSheet.empty).font(Typography.secondary).foregroundStyle(Palette.textSecondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Metrics.xs) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
                            ForEach(Array(row.enumerated()), id: \.offset) { index, cell in
                                Text(verbatim: cell)
                                    .font(index == 0 ? Typography.monoSmall : Typography.secondary)
                                    .foregroundStyle(index == 0 ? Palette.textPrimary : Palette.textSecondary)
                                    .lineLimit(2)
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }
}

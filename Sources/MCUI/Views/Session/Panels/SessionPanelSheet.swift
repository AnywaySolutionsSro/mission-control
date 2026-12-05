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

    static let offlineEmpty = "Offline: nothing to show until the host is back."

    let panel: SessionPanel
    let state: PanelState
    let agent: AgentKind
    /// The MCP sign-in this client asked for, while its server still needs one.
    var signIn: McpSignIn?
    /// What the MCP panel's Sign in says (`AppModel.mcpSignInTitle`).
    let signInTitle: String
    /// The link to the host is down: what shows is as of `state.receivedAt`.
    let isOffline: Bool
    let now: Date
    let onSignIn: (String) -> Void
    let onClose: () -> Void
    /// The MCP panel's "Manage servers…" and "Open in browser"; nil hides them.
    var onManageMcp: (() -> Void)?
    var onOpenMcp: (() -> Void)?
    /// The servers of the session's agent turned off in Octopod: shown dimmed, "Off in Octopod".
    var mcpOff: Set<String> = []

    /// The line under the title: updating, why the last update failed, or how old the
    /// content is while offline; nil when there is nothing to say.
    static func status(_ state: PanelState, isOffline: Bool, now: Date) -> String? {
        if state.isRefreshing, state.content != nil { return updating }
        if let failure = state.failure, state.content != nil { return failure }
        guard isOffline, let at = state.receivedAt else { return nil }
        return "Last updated " + Age.format(from: at, to: now) + " ago · offline"
    }

    /// The status line warns when the last update failed.
    static func statusColor(_ state: PanelState) -> Color {
        state.failure == nil ? Palette.textTertiary : Palette.warning
    }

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
            if let status = Self.status(state, isOffline: isOffline, now: now) {
                if state.isRefreshing {
                    ProgressView().controlSize(.mini)
                }
                Text(verbatim: status)
                    .font(Typography.small)
                    .foregroundStyle(Self.statusColor(state))
                    .lineLimit(1)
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
            placeholder(Self.placeholder(state, isOffline: isOffline), busy: state.isRefreshing)
        case .servers(let servers):
            McpPanel(
                servers: servers, signInTitle: signInTitle, signIn: signIn, onSignIn: onSignIn, onManage: onManageMcp,
                onOpen: onOpenMcp, offInOctopod: mcpOff)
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

    /// What an empty panel says: asking, why the asking failed, offline, or nothing.
    static func placeholder(_ state: PanelState, isOffline: Bool) -> String {
        if state.isRefreshing { return asking }
        if let failure = state.failure { return failure }
        return isOffline ? offlineEmpty : empty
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

import MCProtocol
import SwiftUI

/// A server's **Use in Octopod** switch in the MCP servers sheet (`AppModel.setMcpServer`).
/// Off: every Octopod session of the agent turns the server off with Claude Code's own
/// per-session switch. Octopod writes none of Claude's files.
struct McpUseSwitch: View {
    let isOn: Bool
    let onChange: (Bool) -> Void

    static let title = "Use in Octopod"
    static let help = "Off: Octopod's sessions turn this server off and never ask you to sign in to it. Octopod uses Claude Code's own per-session switch and writes none of its files."

    var body: some View {
        Toggle(isOn: Binding(get: { isOn }, set: onChange)) {
            Text(verbatim: Self.title).font(Typography.small).foregroundStyle(Palette.textSecondary)
        }
        .toggleStyle(.switch)
        .controlSize(.mini)
        .help(Self.help)
        .fixedSize()
    }
}

/// Under a claude.ai connector: only claude.ai removes it, and the link opens it there.
struct McpConnectorHint: View {
    let onOpen: () -> Void

    static let text = "Remove it for good in claude.ai › Settings › Connectors"
    static let linkTitle = "Open claude.ai"

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Text(verbatim: Self.text).font(Typography.small).foregroundStyle(Palette.textTertiary).lineLimit(1)
            Button(action: onOpen) {
                Text(verbatim: Self.linkTitle).font(Typography.small.weight(.semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Palette.accent)
            .help(McpServersOff.connectorSettings.absoluteString)
            .fixedSize()
        }
    }
}

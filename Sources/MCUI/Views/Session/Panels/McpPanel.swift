import MCProtocol
import SwiftUI

/// The session's MCP servers and their state. A server that needs a sign-in offers one:
/// Codex signs in through its protocol (`SessionCommand.mcpLogin`) and the page it opens is
/// shown here as text; Claude can only sign in in its own TUI, so the button opens the
/// session in a terminal.
struct McpPanel: View {
    let servers: [PanelServer]
    let agent: AgentKind
    /// The sign-in this client asked Codex for, and the page it opened.
    let signIn: McpSignIn?
    let onSignIn: (String) -> Void

    static let empty = "This session has no MCP servers."
    static let waiting = "Waiting for Codex's sign-in page…"
    static let unreadable = "Codex sent a sign-in page Octopod can't show."

    static func pageNote(server: String) -> String {
        "Codex's sign-in page for " + server + ". Copy it into a browser:"
    }

    /// What "Sign in" says for the agent.
    static func signInTitle(for agent: AgentKind) -> String {
        agent == .claude ? "Sign in in terminal" : "Sign in"
    }

    static func stateText(_ state: McpServerInfo.State) -> String {
        switch state {
        case .connected: "Connected"
        case .pending: "Connecting…"
        case .failed: "Failed"
        case .needsAuth: "Needs sign-in"
        case .disabled: "Off"
        case .unknown: "Unknown"
        }
    }

    static func tone(_ state: McpServerInfo.State) -> ChipTone {
        switch state {
        case .connected: .success
        case .failed, .needsAuth: .danger
        case .pending, .disabled, .unknown: .neutral
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            if servers.isEmpty {
                Text(verbatim: Self.empty).font(Typography.secondary).foregroundStyle(Palette.textSecondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Metrics.sm) {
                    ForEach(servers) { server in
                        McpServerRow(server: server, agent: agent, onSignIn: onSignIn)
                    }
                }
            }
            if let signIn {
                McpSignInView(signIn: signIn)
            }
        }
    }
}

/// The page Codex opened for a sign-in: its host on a line of its own, then the address.
struct McpSignInView: View {
    let signIn: McpSignIn

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            switch signIn.page {
            case .waiting:
                Text(verbatim: McpPanel.waiting).font(Typography.small).foregroundStyle(Palette.textSecondary)
            case .unreadable:
                Text(verbatim: McpPanel.unreadable).font(Typography.small).foregroundStyle(Palette.warning)
            case .failed(let reason):
                Text(verbatim: reason).font(Typography.small).foregroundStyle(Palette.warning)
            case .page(let host, let url):
                Text(verbatim: McpPanel.pageNote(server: signIn.server))
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
                Text(verbatim: host)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(verbatim: url)
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
            }
        }
    }
}

/// One server: its name, tools and state, and Sign in when it needs one.
struct McpServerRow: View {
    let server: PanelServer
    let agent: AgentKind
    let onSignIn: (String) -> Void

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Text(verbatim: server.name)
                .font(Typography.bodyEmphasis)
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let tools = server.toolCount {
                Text(verbatim: tools == 1 ? "1 tool" : "\(tools) tools")
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
            }
            Spacer(minLength: Metrics.sm)
            Text(verbatim: McpPanel.stateText(server.state))
                .font(Typography.small.weight(.semibold))
                .foregroundStyle(McpPanel.tone(server.state).foreground)
                .padding(.horizontal, Metrics.sm)
                .padding(.vertical, 2)
                .background(McpPanel.tone(server.state).background, in: Capsule())
            if server.state == .needsAuth {
                Button(McpPanel.signInTitle(for: agent), action: signIn)
                    .buttonStyle(PillStyle(kind: .outline))
                    .fixedSize()
            }
        }
        .padding(.vertical, Metrics.xxs)
    }

    /// Sends back the name exactly as the agent reported it.
    func signIn() {
        onSignIn(server.name)
    }
}

import MCProtocol
import SwiftUI

/// The session's MCP servers and their state. A server that needs a sign-in offers one: the
/// agent opens the server's page through its protocol (`SessionCommand.mcpLogin`), and this
/// Mac opens it in the browser; the page is also shown here. With a Studio too old to sign
/// Claude in, the button opens the session in a terminal instead. "Manage servers…" opens the
/// project's MCP servers sheet.
struct McpPanel: View {
    let servers: [PanelServer]
    /// What the Sign in button says (`AppModel.mcpSignInTitle`).
    var signInTitle = "Sign in"
    /// The sign-in this client asked for, and the page the agent opened.
    let signIn: McpSignIn?
    let onSignIn: (String) -> Void
    /// Opens the project's MCP servers sheet; nil hides the button.
    var onManage: (() -> Void)?
    /// Opens the page again.
    var onOpen: (() -> Void)?
    /// The servers turned off in Octopod: dimmed, "Off in Octopod", and never offered a sign-in.
    var offInOctopod: Set<String> = []

    static let empty = "This session has no MCP servers."
    static let waiting = "Waiting for the sign-in page…"
    static let unreadable = "The agent sent a sign-in page Octopod can't show."
    static let manageTitle = "Manage servers…"
    static let restartNote = "Added or changed servers reach this session when it restarts."
    static let offInOctopod = "Off in Octopod"
    /// How much a server turned off in Octopod is dimmed.
    static let offOpacity = 0.5

    static func pageNote(server: String) -> String {
        "The sign-in page for " + server + ":"
    }

    /// How opening the page went, in the user's words; nil before it was tried.
    /// "Open in browser" until it opened once, then "Open again".
    static func openTitle(_ opening: LoginOpening?) -> String {
        if case .opened = opening { return "Open again" }
        return "Open in browser"
    }

    static func openingText(_ opening: LoginOpening?) -> String? {
        switch opening {
        case nil, .idle: "It opens in the browser of this Mac when you click Open in browser."
        case .opening: "Opening it in your browser…"
        case .opened: "Opened in your browser. Finish signing in there; the list updates by itself."
        case .failed(let reason): reason
        }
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
                        McpServerRow(
                            server: server, signInTitle: signInTitle, onSignIn: onSignIn, isOffInOctopod: offInOctopod.contains(server.name))
                    }
                }
            }
            if let signIn {
                McpSignInView(signIn: signIn, onOpen: onOpen)
            }
            if let onManage {
                HStack(spacing: Metrics.sm) {
                    Text(verbatim: Self.restartNote).font(Typography.small).foregroundStyle(Palette.textTertiary)
                    Spacer(minLength: Metrics.sm)
                    Button(action: onManage) { PillLabel(title: Self.manageTitle, symbol: "slider.horizontal.3", key: nil) }
                        .buttonStyle(PillStyle(kind: .outline))
                        .fixedSize()
                }
            }
        }
    }
}

/// The page the agent opened for a sign-in: its host on a line of its own, then the
/// address, how opening it in the browser went, and Open in browser. Nothing opens until
/// the user clicks it.
struct McpSignInView: View {
    let signIn: McpSignIn
    var onOpen: (() -> Void)?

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
                HStack(spacing: Metrics.sm) {
                    if let text = McpPanel.openingText(signIn.opening) {
                        Text(verbatim: text).font(Typography.small).foregroundStyle(Self.openingColor(signIn.opening))
                    }
                    Spacer(minLength: Metrics.sm)
                    if let onOpen, signIn.opening != .opening {
                        Button(action: onOpen) { PillLabel(title: McpPanel.openTitle(signIn.opening), symbol: "safari", key: nil) }
                            .buttonStyle(PillStyle(kind: .quiet))
                            .fixedSize()
                    }
                }
            }
        }
    }

    static func openingColor(_ opening: LoginOpening?) -> Color {
        if case .failed = opening { return Palette.warning }
        return Palette.textSecondary
    }
}

/// One server: its name, tools and state, and Sign in when it needs one. A server turned off
/// in Octopod is dimmed and says so instead of its state.
struct McpServerRow: View {
    let server: PanelServer
    var signInTitle = "Sign in"
    let onSignIn: (String) -> Void
    var isOffInOctopod = false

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
            let tone = isOffInOctopod ? ChipTone.neutral : McpPanel.tone(server.state)
            Text(verbatim: isOffInOctopod ? McpPanel.offInOctopod : McpPanel.stateText(server.state))
                .font(Typography.small.weight(.semibold))
                .foregroundStyle(tone.foreground)
                .padding(.horizontal, Metrics.sm)
                .padding(.vertical, 2)
                .background(tone.background, in: Capsule())
            if server.state == .needsAuth, !isOffInOctopod {
                Button(signInTitle, action: signIn)
                    .buttonStyle(PillStyle(kind: .outline))
                    .fixedSize()
            }
        }
        .padding(.vertical, Metrics.xxs)
        .opacity(isOffInOctopod ? McpPanel.offOpacity : 1)
    }

    /// Sends back the name exactly as the agent reported it.
    func signIn() {
        onSignIn(server.name)
    }
}

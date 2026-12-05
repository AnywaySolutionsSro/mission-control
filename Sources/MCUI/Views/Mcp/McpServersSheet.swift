import MCProtocol
import SwiftUI

/// The window's MCP servers sheet (`AppModel.mcp`).
struct McpSheets: ViewModifier {
    let model: AppModel

    func body(content: Content) -> some View {
        content.sheet(isPresented: isShown, content: sheet)
    }

    func sheet() -> McpServersSheet {
        McpServersSheet(model: model)
    }

    var isShown: Binding<Bool> {
        let mcp = model.mcp
        return Binding(get: { mcp.sheet != nil }, set: { if !$0 { mcp.close() } })
    }
}

/// One agent's MCP servers for a project, or the user's own: the list with each server's
/// state and scope, Add, Edit, Remove and Sign in; the add or edit form; and the exact
/// commands a change runs, which only Run sends. Keyboard first: every key is a row of
/// `ShortcutCatalog.mcp`, and its hint is drawn from there.
struct McpServersSheet: View {
    let model: AppModel

    static let size = CGSize(width: 620, height: 560)
    static let restartNote = "New sessions use the servers as listed. A running session picks up a change when it restarts."
    static let userSubtitle = "Your own servers: every project's sessions get them."

    var body: some View {
        let mcp = model.mcp
        VStack(alignment: .leading, spacing: Metrics.md) {
            McpSheetHeader(model: model)
            if let notice = mcp.notice {
                SettingsNote(symbol: notice.succeeded ? "checkmark.circle" : "exclamationmark.triangle", text: notice.text)
            }
            switch mcp.phase {
            case .list:
                McpServerListView(model: model)
            case .form(let draft):
                McpServerFormView(mcp: mcp, draft: draft)
            case .confirm(let preview):
                McpChangeConfirmView(mcp: mcp, preview: preview, isRunning: false, before: mcp.editing)
            case .running(let preview):
                McpChangeConfirmView(mcp: mcp, preview: preview, isRunning: true, before: mcp.editing)
            }
        }
        .padding(Metrics.xl)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .background(Layers.sheet)
    }
}

/// The title, the project or "your servers", the agent switch and Refresh.
struct McpSheetHeader: View {
    let model: AppModel

    var body: some View {
        let mcp = model.mcp
        VStack(alignment: .leading, spacing: Metrics.xs) {
            HStack(spacing: Metrics.sm) {
                Image(systemName: "server.rack").foregroundStyle(Palette.textSecondary).accessibilityHidden(true)
                Text(verbatim: "MCP servers").font(Typography.title).foregroundStyle(Palette.textPrimary)
                if mcp.isLoading {
                    ProgressView().controlSize(.mini)
                }
                Spacer(minLength: Metrics.sm)
                ForEach([AgentKind.claude, .codex], id: \.self) { agent in
                    McpAgentChip(mcp: mcp, agent: agent)
                }
            }
            Text(verbatim: Self.subtitle(mcp.sheet))
                .font(Typography.small)
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    static func subtitle(_ sheet: McpSheet?) -> String {
        guard let path = sheet?.projectPath else { return McpServersSheet.userSubtitle }
        return "This project’s servers and your own: " + CardText.plain(path, maxLength: AppModel.Limits.summary)
    }
}

/// One agent's switch in the header; off while a form or confirmation is open.
struct McpAgentChip: View {
    let mcp: McpServersModel
    let agent: AgentKind

    var body: some View {
        OptionChip(title: AgentBadge.style(for: agent).label, symbol: nil, isSelected: mcp.sheet?.agent == agent, action: choose)
            .disabled(!mcp.phase.isList)
    }

    func choose() {
        mcp.show(agent: agent)
    }
}

/// The servers, the keyboard's row marked, with what each row can do.
struct McpServerListView: View {
    let model: AppModel
    @FocusState private var focused: Bool

    static let empty = "No MCP servers yet. Add one with n."
    static let loading = "Reading the servers…"

    var body: some View {
        let mcp = model.mcp
        let servers = mcp.list?.servers ?? []
        VStack(alignment: .leading, spacing: Metrics.sm) {
            if let failure = mcp.list?.failure {
                SettingsNote(symbol: "exclamationmark.triangle", text: CardText.plain(failure, maxLength: AppModel.Limits.toast))
            }
            if servers.isEmpty {
                Text(verbatim: mcp.isLoading ? Self.loading : Self.empty)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    ForEach(servers) { server in
                        McpServerEntryRow(model: model, server: server, isSelected: mcp.selectedServer?.id == server.id)
                    }
                }
            }
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onKeyPress(phases: .down, action: handle)
            .onAppear { focused = true }
            Spacer(minLength: 0)
            footer
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            Text(verbatim: McpServersSheet.restartNote).font(Typography.small).foregroundStyle(Palette.textTertiary)
            HStack(spacing: Metrics.sm) {
                Text(verbatim: Self.hints).font(Typography.small).foregroundStyle(Palette.textTertiary).lineLimit(1)
                Spacer(minLength: Metrics.sm)
                Button(action: model.mcp.refresh) { PillLabel(title: "Refresh", symbol: "arrow.clockwise", key: nil) }
                    .buttonStyle(PillStyle(kind: .quiet))
                    .fixedSize()
                Button(action: model.mcp.beginAdd) {
                    PillLabel(title: "Add server", symbol: "plus", key: AssistantKeys.hint(for: .addMcpServer, in: .mcpServers))
                }
                .buttonStyle(PillStyle(kind: .primary))
                .fixedSize()
                Button(action: model.mcp.close) { PillLabel(title: "Done", symbol: nil, key: "esc") }
                    .buttonStyle(PillStyle(kind: .outline))
                    .keyboardShortcut(.cancelAction)
                    .fixedSize()
            }
        }
    }

    /// "J next · E edit · ⌫ remove · S sign in · U use in Octopod · A other agent", from the catalog.
    static var hints: String {
        let pairs: [(KeyIntent, String)] = [
            (.moveNext, "next"), (.editMcpServer, "edit"), (.removeMcpServer, "remove"), (.signInMcpServer, "sign in"),
            (.toggleMcpUse, "use in Octopod"), (.switchMcpAgent, "other agent"),
        ]
        return pairs.compactMap { intent, word in AssistantKeys.hint(for: intent, in: .mcpServers).map { $0 + " " + word } }
            .joined(separator: " · ")
    }

    func handle<Event: KeyEventRepresentable>(_ event: Event) -> KeyPress.Result {
        model.mcpKey(KeyInput(event)) ? .handled : .ignored
    }
}

/// One server: name, scope, kind and what it runs or reaches, its state and issue, and its
/// actions.
struct McpServerEntryRow: View {
    let model: AppModel
    let server: McpServerEntry
    let isSelected: Bool

    /// The sheet's agent; Claude while it closes.
    var agent: AgentKind { model.mcp.sheet?.agent ?? .claude }

    var isOff: Bool { model.mcpOffNames(agent).contains(server.name) }

    var body: some View {
        let state = model.mcpState(of: server)
        let isOff = isOff
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            HStack(spacing: Metrics.sm) {
                Text(verbatim: server.name).font(Typography.bodyEmphasis).foregroundStyle(Palette.textPrimary).lineLimit(1)
                    .opacity(isOff ? McpPanel.offOpacity : 1)
                Chip(text: Self.scopeText(server.scope), tone: .neutral)
                Spacer(minLength: Metrics.sm)
                Chip(
                    text: isOff ? McpPanel.offInOctopod : Self.stateText(state, live: server.signInSession != nil),
                    tone: isOff ? .neutral : McpPanel.tone(state))
                actions(isOff ? .disabled : state)
            }
            HStack(spacing: Metrics.sm) {
                Text(verbatim: Self.target(server))
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .opacity(isOff ? McpPanel.offOpacity : 1)
                Spacer(minLength: Metrics.sm)
                if model.canTurnOffMcp(agent) {
                    McpUseSwitch(isOn: !isOff, onChange: setUse)
                }
            }
            if let issue = server.issue, !isOff {
                Text(verbatim: issue).font(Typography.small).foregroundStyle(Palette.warning).lineLimit(2)
            }
            if agent == .claude, McpServersOff.isConnector(server.name) {
                McpConnectorHint(onOpen: model.openConnectorSettings)
            }
            if let signIn = model.mcpSignIn(for: server), !isOff {
                McpSignInView(signIn: signIn, onOpen: openPage)
            }
        }
        .padding(Metrics.sm)
        .background(isSelected ? Palette.well : Color.clear, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
    }

    @ViewBuilder private func actions(_ state: McpServerInfo.State) -> some View {
        if state == .needsAuth {
            Button(action: signIn) { PillLabel(title: "Sign in", symbol: nil, key: nil) }
                .buttonStyle(PillStyle(kind: .primary))
                .disabled(server.signInSession == nil)
                .help(Self.signInHelp(server, agent: model.mcp.sheet?.agent))
                .fixedSize()
        }
        if server.isEditable {
            Button(action: edit) { PillLabel(title: "Edit", symbol: nil, key: nil) }
                .buttonStyle(PillStyle(kind: .quiet))
                .disabled(!server.canEdit)
                .help(server.canEdit ? "Change the server's settings" : Self.cutHelp)
                .fixedSize()
            Button(action: remove) { PillLabel(title: "Remove", symbol: nil, key: nil) }
                .buttonStyle(PillStyle(kind: .quiet))
                .fixedSize()
        }
    }

    /// "Open in browser" for this server's page.
    func openPage() {
        server.signInSession.map(model.openMcpPage)
    }

    func select() {
        model.mcp.selected = server.id
    }

    /// The **Use in Octopod** switch moved.
    func setUse(_ use: Bool) {
        model.setMcpServer(server.name, use: use, agent: agent)
    }

    func signIn() {
        model.signInMcpServer(server)
    }

    func edit() {
        model.mcp.beginEdit(server)
    }

    func remove() {
        model.mcp.remove(server)
    }

    static let cutHelp = "Part of this server was too long or unusual to read back, so Octopod can't write it back as it is."

    /// Why Sign in is off, or what it does.
    static func signInHelp(_ server: McpServerEntry, agent: AgentKind?) -> String {
        server.signInSession == nil ? noSession(agent) : "Open the server’s sign-in page"
    }

    /// The sheet's agent; Claude when the sheet is closing.
    static func noSession(_ agent: AgentKind?) -> String {
        "Start a " + AgentBadge.style(for: agent ?? .claude).label + " session in this project to sign in."
    }

    static func scopeText(_ scope: McpScope) -> String {
        switch scope {
        case .local: "This project, you"
        case .project: "Project (.mcp.json)"
        case .user: "Yours"
        case .unknown: "Managed elsewhere"
        }
    }

    /// The state, and whether a live session reported it: Codex's list does not connect.
    static func stateText(_ state: McpServerInfo.State, live: Bool) -> String {
        state == .unknown && !live ? "Not checked" : McpPanel.stateText(state)
    }

    /// The program and its arguments, or the address with its kind.
    static func target(_ server: McpServerEntry) -> String {
        switch server.transport {
        case .stdio: ([server.command ?? ""] + server.args).map(McpCommandText.shown).joined(separator: " ")
        case .http, .sse: (server.url ?? "") + " (" + server.transport.rawValue.uppercased() + ")"
        case .unknown: server.url ?? server.command ?? ""
        }
    }
}

extension McpServersModel.Phase {
    var isList: Bool {
        if case .list = self { true } else { false }
    }
}

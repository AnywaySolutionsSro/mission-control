import MCProtocol
import SwiftUI

/// What the header's "more" popover shows: its menu, or the session's ports.
enum SessionMorePanel: Equatable {
    case menu, ports
}

/// The header's "…" button: the session's secondary tools behind one icon, so the header
/// keeps to what you reach for all the time. Review changes opens the review pane, Ports
/// turns the popover into the session's dev servers, Artifacts opens its sheet.
///
/// While it is on screen the session's ports are watched and its change count is asked for
/// once, so the menu shows both counts; a dot on the button says there is something to see.
struct SessionMoreButton: View {
    let model: AppModel
    let session: SessionRowModel
    /// The host runs on this Mac: artifacts are revealed, not downloaded.
    let isLocal: Bool
    /// The facts the header's line left out (SES1), shown at the top of the menu. Read only
    /// while the menu is open, so what they read (the running agents) redraws nothing else.
    var folded: () -> [String] = { [] }
    @State private var isOpen = false
    @State private var panel: SessionMorePanel
    @State private var isShowingArtifacts = false

    /// `panel` is what the popover shows first (previews and tests; the menu otherwise).
    init(
        model: AppModel, session: SessionRowModel, isLocal: Bool, folded: @escaping () -> [String] = { [] },
        panel: SessionMorePanel = .menu
    ) {
        self.model = model
        self.session = session
        self.isLocal = isLocal
        self.folded = folded
        _panel = State(initialValue: panel)
    }

    static let title = "Rename, open in terminal, panels, review changes, ports and artifacts"

    var body: some View {
        Button(action: toggle) {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: Metrics.controlHeight, height: Metrics.controlHeight)
        }
        .buttonStyle(IconButtonStyle(isOn: isOpen))
        .overlay(alignment: .topTrailing) {
            Circle()
                .fill(Palette.accent)
                .frame(width: 6, height: 6)
                .padding(Metrics.xs)
                .opacity(Self.hasNews(changes: model.changeCounts[session.id], ports: portCount) ? 1 : 0)
                .allowsHitTesting(false)
        }
        .help(Self.title)
        .accessibilityLabel(Text(verbatim: Self.title))
        .popover(isPresented: $isOpen, arrowEdge: .bottom, content: popover)
        .sheet(isPresented: $isShowingArtifacts, content: artifacts)
        .onAppear(perform: appeared)
        .onDisappear(perform: disappeared)
    }

    private var portCount: Int {
        model.ports.ports(for: [session.id]).count
    }

    /// Changed files or listening ports: worth a look.
    static func hasNews(changes: Int?, ports: Int) -> Bool {
        (changes ?? 0) > 0 || ports > 0
    }

    @ViewBuilder func popover() -> some View {
        switch panel {
        case .menu:
            SessionMoreMenu(
                reviewTitle: model.reviewButtonTitle(sessionId: session.id),
                portsTitle: PortsButton.title(count: portCount),
                onReview: openReview, onPorts: showPorts, onArtifacts: openArtifacts, onRename: rename,
                terminal: SessionMoreTerminal(isInTerminal: model.isInTerminal(session.id), perform: toggleTerminal),
                onPanel: panelAction, folded: folded())
        case .ports:
            PortsPopover(ports: model.ports, sessionIds: [session.id])
        }
    }

    func artifacts() -> ArtifactsPanel {
        ArtifactsPanel(
            model: model.artifacts, sessionId: session.id, projectName: session.projectName, isLocal: isLocal,
            now: model.now, onClose: closeArtifacts)
    }

    /// Always opens on the menu, whatever it showed last.
    func toggle() {
        panel = .menu
        isOpen.toggle()
    }

    func openReview() {
        isOpen = false
        model.openReview(sessionId: session.id)
    }

    func showPorts() {
        panel = .ports
    }

    func rename() {
        isOpen = false
        model.beginRename(sessionId: session.id)
    }

    /// Open in terminal (asking first while it works), or Return to Octopod.
    func toggleTerminal() {
        isOpen = false
        if model.isInTerminal(session.id) {
            model.returnFromTerminal(sessionId: session.id)
        } else {
            model.openInTerminal(sessionId: session.id)
        }
    }

    /// The panels, while the conversation is here (in a terminal, the agent's TUI answers).
    var panelAction: ((SessionPanel) -> Void)? {
        guard !model.isInTerminal(session.id) else { return nil }
        return openPanel
    }

    func openPanel(_ panel: SessionPanel) {
        isOpen = false
        model.open(panel, sessionId: session.id)
    }

    func openArtifacts() {
        isOpen = false
        isShowingArtifacts = true
    }

    func closeArtifacts() {
        isShowingArtifacts = false
    }

    func appeared() {
        model.ports.watch([session.id])
        model.refreshChangeCount(sessionId: session.id)
    }

    func disappeared() {
        model.ports.unwatch([session.id])
    }
}

/// The "more" menu: one row per tool, each saying what it opens.
struct SessionMoreMenu: View {
    static let width: CGFloat = 300

    let reviewTitle: String
    let portsTitle: String
    let onReview: () -> Void
    let onPorts: () -> Void
    let onArtifacts: () -> Void
    /// Names the session (W4-NAME); nil leaves the row out.
    var onRename: (() -> Void)?
    /// Open in terminal or Return to Octopod (⌘T); nil leaves the row out.
    var terminal: SessionMoreTerminal?
    /// Opens one of the session's panels; nil leaves them out (in a terminal, the agent's
    /// own TUI answers instead).
    var onPanel: ((SessionPanel) -> Void)?
    /// The facts the header's line left out, one line each.
    var folded: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            if !folded.isEmpty {
                VStack(alignment: .leading, spacing: Metrics.xxs) {
                    ForEach(folded, id: \.self) { line in
                        Text(verbatim: line)
                            .font(Typography.secondary)
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(.horizontal, Metrics.sm)
                .padding(.vertical, Metrics.xs)
                .accessibilityElement(children: .combine)
                Divider().padding(.vertical, Metrics.xxs)
            }
            if let onRename {
                MenuRow(
                    title: "Rename", detail: "Give it a name of your own (⌘⇧R)", symbol: "pencil",
                    isChecked: false, isEnabled: true, action: onRename)
            }
            if let terminal {
                MenuRow(
                    title: terminal.title, detail: terminal.detail, symbol: terminal.symbol,
                    isChecked: false, isEnabled: true, action: terminal.perform)
            }
            MenuRow(
                title: reviewTitle, detail: "The diff and files this session changed",
                symbol: "doc.text.magnifyingglass", isChecked: false, isEnabled: true, action: onReview)
            MenuRow(
                title: portsTitle, detail: "Dev servers this session listens on", symbol: "network",
                isChecked: false, isEnabled: true, action: onPorts)
            MenuRow(
                title: "Artifacts", detail: "Files it made, build outputs and pinned files",
                symbol: "shippingbox", isChecked: false, isEnabled: true, action: onArtifacts)
            if let onPanel {
                Divider().padding(.vertical, Metrics.xxs)
                ForEach(SessionPanel.allCases, id: \.self) { panel in
                    PanelMenuRow(panel: panel, onPanel: onPanel)
                }
            }
        }
        .padding(Metrics.xs + 2)
        .frame(width: Self.width, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "Session tools"))
    }
}

/// The More menu's terminal row: what it says depends on where the conversation is.
@MainActor
struct SessionMoreTerminal {
    let isInTerminal: Bool
    let perform: () -> Void

    var title: String { isInTerminal ? TerminalHandoffBar.returnTitle : "Open in terminal" }
    var detail: String {
        isInTerminal ? "Close the terminal and carry on here (⌘T)" : "Work in the agent's own TUI; asks first while it works (⌘T)"
    }
    var symbol: String { isInTerminal ? "arrow.uturn.backward" : "terminal" }
}

/// One panel's row in the More menu.
struct PanelMenuRow: View {
    let panel: SessionPanel
    let onPanel: (SessionPanel) -> Void

    var body: some View {
        MenuRow(title: panel.title, detail: panel.detail, symbol: panel.symbol, isChecked: false, isEnabled: true, action: open)
    }

    func open() {
        onPanel(panel)
    }
}

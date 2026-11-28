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
    @State private var isOpen = false
    @State private var panel: SessionMorePanel
    @State private var isShowingArtifacts = false

    /// `panel` is what the popover shows first (previews and tests; the menu otherwise).
    init(model: AppModel, session: SessionRowModel, isLocal: Bool, panel: SessionMorePanel = .menu) {
        self.model = model
        self.session = session
        self.isLocal = isLocal
        _panel = State(initialValue: panel)
    }

    static let title = "Rename, review changes, ports and artifacts"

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
                onReview: openReview, onPorts: showPorts, onArtifacts: openArtifacts, onRename: rename)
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

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            if let onRename {
                MenuRow(
                    title: "Rename", detail: "Give it a name of your own (⌘⇧R)", symbol: "pencil",
                    isChecked: false, isEnabled: true, action: onRename)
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
        }
        .padding(Metrics.xs + 2)
        .frame(width: Self.width, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "Session tools"))
    }
}

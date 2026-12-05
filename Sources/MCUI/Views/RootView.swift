import MCProtocol
import SwiftUI

/// The main window: flat sidebar, the selected area, and overlays.
///
/// The sidebar floats over a slot of its reserved width, so expanding it on hover overlays
/// the content instead of re-laying it out; only pinning it widens the slot. The slot moves
/// with `PanelMotion`: the content's leading edge moves a little on each frame, and an open
/// conversation keeps its text width until the move settles (FEEL1).
public struct RootView: View {
    @Bindable var model: AppModel
    let terminalHost: HostAddress?
    let sidebar: SidebarLayout
    /// The app's settings, for the sidebar's theme switch; nil leaves the switch out.
    let settings: AppSettings?
    @FocusState private var keyboardFocused: Bool
    /// The sidebar's slot as drawn: full or rail, and moving.
    @State private var slot: PanelMotion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.renderProbe) private var probe

    /// The smallest the window gets while a role runs.
    static let minimumSize = CGSize(width: 960, height: 620)

    public init(
        model: AppModel, terminalHost: HostAddress?, sidebar: SidebarLayout = SidebarLayout(), settings: AppSettings? = nil
    ) {
        self.model = model
        self.terminalHost = terminalHost
        self.sidebar = sidebar
        self.settings = settings
        _slot = State(initialValue: PanelMotion(isOpen: sidebar.reservesFullWidth))
    }

    /// How much the content narrows when the slot widens.
    static let slotTravel = Metrics.sidebarWidth - Metrics.sidebarRailWidth

    /// The slot's width as drawn.
    static func slotWidth(isFull: Bool) -> CGFloat {
        (isFull ? Metrics.sidebarWidth : Metrics.sidebarRailWidth) + 2 * Metrics.windowInset
    }

    func slotChanged() {
        PanelMotion.move($slot, to: sidebar.reservesFullWidth, animation: PanelMotion.animation(reduceMotion: reduceMotion))
    }

    var hostLabel: String {
        terminalHost?.value ?? "This Mac"
    }

    public var body: some View {
        HStack(spacing: 0) {
            Color.clear
                .frame(width: Self.slotWidth(isFull: slot.isOpen))
            // The banners above the content, placed without measuring it (`TopBannersLayout`).
            TopBannersLayout {
                VStack(spacing: 0) {
                    // While any standing grant is live, on every client (assistant spec §7.3).
                    GrantChip(model: model)
                    ConnectionBanner(
                        state: model.connection, hostLabel: hostLabel, offlineSince: model.offlineSince,
                        isShown: model.showsConnectionBanner)
                    RecoveryBanner(model: model)
                    LingeringBanner(model: model)
                    QueuedActionsView(model: model)
                }
                // Drawn above the content, whatever the layout's order.
                .zIndex(1)
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay { reviewPane }
                    // ⌘K outside a session: over the area, under the window's banners.
                    .overlay { AnywherePalette(model: model) }
                    // Over the content, never in its layout: a drop moves nothing (spec §7a row 3).
                    .overlay(alignment: .top) { ReconnectChipView(chip: model.reconnectChip) }
            }
            .environment(\.conversationWidthChange, slot.widthChange(narrowingBy: Self.slotTravel))
        }
        .overlay(alignment: .leading) {
            Sidebar(model: model, hostLabel: hostLabel, layout: sidebar, settings: settings)
                .padding(Metrics.windowInset)
        }
        .background { Backdrop(isWaiting: model.waitingCount > 0) }
        // The supervisor panel, in every area (⌘J): over the content, never re-laying it out.
        // Home docks it (or, narrow, draws this same overlay itself), and the Supervisor page
        // shows it as its thread column: never a second copy.
        .overlay(alignment: .trailing) {
            if !model.isShowingHome && !model.isShowingSupervisorPage {
                SupervisorPanelOverlay(model: model)
            }
        }
        .overlay(alignment: .bottom) { ToastView(model: model) }
        .overlay { composer }
        .modifier(GitSheets(model: model.git))
        .modifier(McpSheets(model: model))
        // A table's Open, from any conversation, plan or page under the root.
        .modifier(TableViewerHost(presence: model.tableViewChanged))
        .overlay { signIn }
        .overlay { GrantSheetHost(model: model) }
        // The shortcut overlay (`?`, ⌘/), over everything.
        .overlay { ShortcutOverlayHost(model: model) }
        .reconcilesFocus(model)
        .onChange(of: sidebar.reservesFullWidth, slotChanged)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification), perform: windowBecameKey)
        // While a live terminal or the composer has the keyboard, the root takes no focus: it would take it
        // back, and keys typed into the session would never arrive.
        .focusable(model.rootTakesKeyboard)
        .focusEffectDisabled()
        .focused($keyboardFocused)
        .onKeyPress(phases: .down, action: handle)
        .onAppear(perform: focusKeyboard)
        .onChange(of: model.blurToken, focusKeyboard)
        .onChange(of: model.rootTakesKeyboard, focusKeyboard)
        .onChange(of: model.isComposingSession, composerChanged)
        .task { await model.runClock() }
        .onAppear(perform: model.coalesceTimelineFrames)
        // The window's minimum, answered without measuring the window (FEEL3).
        .windowMinimum(width: Self.minimumSize.width, height: Self.minimumSize.height, probe: probe)
    }

    @ViewBuilder private var content: some View {
        if let page = model.projectPage {
            ProjectPage(model: model, page: page, isLocal: terminalHost == nil)
        } else {
            areaContent
        }
    }

    @ViewBuilder private var areaContent: some View {
        switch model.selection.area {
        case .home: HomeView(model: model, hostLabel: hostLabel)
        case .inbox: InboxView(model: model)
        case .sessions: SessionsBoard(model: model, host: terminalHost)
        case .decided: DecidedFeed(model: model)
        case .supervisor: SupervisorPage(model: model)
        case .dashboard: DashboardView(model: model)
        }
    }

    /// The Review pane over the content while a session's review is open (`ReviewView`).
    @ViewBuilder private var reviewPane: some View {
        if let review = model.review {
            ReviewView(model: model, review: review)
                .padding(Metrics.windowInset)
        }
    }

    @ViewBuilder private var composer: some View {
        if model.isComposingSession {
            NewSessionSheet(model: model)
                .transition(.opacity)
        }
    }

    /// The sign-in a session (its banner or agent menu) started.
    @ViewBuilder private var signIn: some View {
        if let flow = model.agents.login, flow.origin == .session {
            SignInSheet(model: model, flow: flow, terminalHost: terminalHost)
                .transition(.opacity)
        }
    }

    /// A window became key: a focused card's decision keys pause (`AppModel.windowBecameKey`).
    func windowBecameKey(_ notification: Notification) {
        model.windowBecameKey(notification)
    }

    func handle<Event: KeyEventRepresentable>(_ event: Event) -> KeyPress.Result {
        model.handle(KeyInput(event)) ? .handled : .ignored
    }

    /// The panel takes the keyboard itself (`NewSessionKeyCatcher`); when it closes, the
    /// window (or the live terminal, see `NewSessionKeyView`) gets it back.
    func composerChanged() {
        if !model.isComposingSession {
            focusKeyboard()
        }
    }

    /// Takes the keyboard when it's the window's turn; never actively gives it away. Setting the
    /// focus state to false cleared the first responder, which knocked the keyboard out of the
    /// composer (or terminal) that had just asked for it — the composer then reported "not
    /// focused", the root took the keyboard back, and the composer could never be focused.
    /// When the root is not focusable, whoever claims the keyboard simply takes it.
    func focusKeyboard() {
        if model.rootTakesKeyboard {
            keyboardFocused = true
        }
    }
}

/// Neutral grey canvas, a touch lighter at the top, with a faint amber haze on the
/// right only while anything waits on you.
struct Backdrop: View {
    static let glowCenter = UnitPoint(x: 0.4, y: 0)
    static let glowRadius: CGFloat = 520

    let isWaiting: Bool

    var body: some View {
        ZStack(alignment: .top) {
            Palette.canvas
            LinearGradient(colors: [Palette.canvasTop, Palette.canvas], startPoint: .top, endPoint: .center)
            // The accent glow: a gradient, never a blur (blur does not render offscreen).
            RadialGradient(
                colors: [Layers.glow, .clear],
                center: Self.glowCenter,
                startRadius: 0,
                endRadius: Self.glowRadius
            )
            RadialGradient(
                colors: [Palette.signalGlow.opacity(0.45), .clear],
                center: .topTrailing,
                startRadius: 0,
                endRadius: 560
            )
            .opacity(isWaiting ? 1 : 0)
        }
        .ignoresSafeArea()
    }
}

/// A short-lived flat capsule, e.g. "already denied elsewhere".
struct ToastView: View {
    let model: AppModel

    var body: some View {
        if let toast = model.toast {
            let tone = Self.tone(toast.kind)
            HStack(spacing: Metrics.sm + 2) {
                Image(systemName: Self.symbol(toast.kind))
                    .foregroundStyle(tone.foreground)
                Text(verbatim: toast.message)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(2)
                if toast.canUndo {
                    Button(action: model.undoToast) {
                        Text("Undo").font(Typography.bodyEmphasis)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.accent)
                    // ⌘Z is decided when pressed, by `UndoKeyMonitor`, never by a shortcut here.
                    .help("Undo (⌘Z)")
                }
                Button(action: model.dismissToast) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.textTertiary)
            }
            .padding(.horizontal, Metrics.lg)
            .padding(.vertical, Metrics.md)
            .background(Layers.sheet, in: Capsule())
            .flatLayer(Capsule(), fill: tone.background, stroke: tone.foreground.opacity(0.35), floating: true)
            .padding(.bottom, Metrics.xxl)
            .transition(Motion.toastTransition)
            .task(id: toast.id) { await model.autoDismissToast(id: toast.id) }
            .onHover(perform: model.undoToastHovered)
            // Closing the window sends what the toast held back.
            .onDisappear { model.flushHeldAction(toastId: toast.id) }
        }
    }

    static func symbol(_ kind: Toast.Kind) -> String {
        switch kind {
        case .conflict: "arrow.triangle.2.circlepath"
        case .error: "exclamationmark.triangle"
        case .info: "checkmark.circle"
        }
    }

    /// A conflict or a confirmation is information (blue); an error is red.
    static func tone(_ kind: Toast.Kind) -> ChipTone {
        switch kind {
        case .conflict, .info: .accent
        case .error: .danger
        }
    }
}

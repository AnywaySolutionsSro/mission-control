import MCProtocol
import SwiftUI

/// The main window: flat sidebar, the selected area, and overlays.
///
/// The sidebar floats over a slot of its reserved width, so expanding it on hover overlays
/// the content instead of re-laying it out; only pinning it widens the slot.
public struct RootView: View {
    @Bindable var model: AppModel
    let terminalHost: HostAddress?
    let sidebar: SidebarLayout
    @FocusState private var keyboardFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: AppModel, terminalHost: HostAddress?, sidebar: SidebarLayout = SidebarLayout()) {
        self.model = model
        self.terminalHost = terminalHost
        self.sidebar = sidebar
    }

    var hostLabel: String {
        terminalHost?.value ?? "This Mac"
    }

    public var body: some View {
        HStack(spacing: 0) {
            Color.clear
                .frame(width: sidebar.reservedWidth + 2 * Metrics.windowInset)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .top, spacing: 0) {
                    ConnectionBanner(state: model.connection, hostLabel: hostLabel)
                }
        }
        .overlay(alignment: .leading) {
            Sidebar(model: model, hostLabel: hostLabel, layout: sidebar)
                .padding(Metrics.windowInset)
        }
        .animation(Motion.sidebar(reduceMotion: reduceMotion), value: sidebar.isPinned)
        .background { Backdrop(isWaiting: model.waitingCount > 0) }
        // The supervisor panel, in every area (⌘J): over the content, never re-laying it out.
        .overlay(alignment: .trailing) { SupervisorPanelOverlay(model: model) }
        .overlay(alignment: .bottom) { ToastView(model: model) }
        .overlay { composer }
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
        .frame(minWidth: 960, minHeight: 620)
    }

    @ViewBuilder private var content: some View {
        if let page = model.projectPage {
            ProjectPage(model: model, page: page)
        } else {
            areaContent
        }
    }

    @ViewBuilder private var areaContent: some View {
        switch model.selection.area {
        case .inbox: InboxView(model: model)
        case .sessions: SessionsBoard(model: model, host: terminalHost)
        case .decided: DecidedFeed(model: model)
        }
    }

    @ViewBuilder private var composer: some View {
        if model.isComposingSession {
            NewSessionSheet(model: model)
                .transition(.opacity)
        }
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
            .task(id: toast.id) { await model.autoDismissToast() }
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

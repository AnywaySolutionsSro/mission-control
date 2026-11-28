import MCProtocol
import SwiftUI

/// The main window: glass sidebar, the selected area, and overlays.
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
        .overlay(alignment: .bottom) { ToastView(model: model) }
        .overlay { composer }
        // While a live terminal shows, the root takes no focus: it would take the keyboard
        // back from the terminal, and keys typed into the session would never arrive.
        .focusable(!model.showsLiveTerminal)
        .focusEffectDisabled()
        .focused($keyboardFocused)
        .onKeyPress(phases: .down, action: handle)
        .onAppear(perform: focusKeyboard)
        .onChange(of: model.blurToken, focusKeyboard)
        .onChange(of: model.showsLiveTerminal, focusKeyboard)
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

    func focusKeyboard() {
        keyboardFocused = !model.showsLiveTerminal
    }
}

/// Neutral grey canvas, a touch lighter at the top, with a faint amber haze on the
/// right only while anything waits on you.
struct Backdrop: View {
    let isWaiting: Bool

    var body: some View {
        ZStack(alignment: .top) {
            Palette.canvas
            LinearGradient(colors: [Palette.canvasTop, Palette.canvas], startPoint: .top, endPoint: .center)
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

/// A short-lived glass capsule, e.g. "already denied elsewhere".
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
            .background(tone.background, in: Capsule())
            .background(Palette.surface.opacity(0.85), in: Capsule())
            .mcGlass(in: Capsule())
            .overlay(Capsule().strokeBorder(tone.foreground.opacity(0.35), lineWidth: 1))
            .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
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

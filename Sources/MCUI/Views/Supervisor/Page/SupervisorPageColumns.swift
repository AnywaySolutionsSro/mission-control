import MCProtocol
import SwiftUI

/// The page's columns under its header, left to right: goals or memory (narrow; hidden by its
/// button, ⌃⌘G, or a narrow page), the thread (the main column, never narrower than
/// `SupervisorPageLayout.chatMinWidth`) and the feed. A column the page has no room for shows
/// over the thread's edge while asked for, without moving the thread.
///
/// The goals column moves as FEEL1's side panels do (`PanelMotion`): its width animates with
/// the sidebar's spring, its content rides out at full width, clipped and inert, and leaves
/// the tree once hidden. While it moves the thread's messages hold their text width
/// (`conversationWidthChange`, `SupervisorPanelThread`) and rewrap once, when it settles. A
/// change that comes with a new page width (a window being resized past 1 300 pt) is not
/// animated. A column over the thread slides in with a short ease. Under Reduce Motion
/// nothing animates.
struct SupervisorPageColumns: View {
    typealias Layout = SupervisorPageLayout

    let model: AppModel
    let columns: SupervisorPageLayout.Columns
    /// The page's width, so a change of columns caused by resizing is told from a toggle.
    var width: CGFloat = 0
    /// The goals column as drawn: open or closed, and moving.
    @State private var goals: PanelMotion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel, columns: SupervisorPageLayout.Columns, width: CGFloat = 0) {
        self.model = model
        self.columns = columns
        self.width = width
        _goals = State(initialValue: PanelMotion(isOpen: columns.goals == .column))
    }

    /// The columns' coordinate space, where the composer's top is measured.
    static let space = "supervisorColumns"
    /// Where the thread's composer starts, in `space`: a column over the thread ends above it.
    @State private var composerTop: CGFloat?

    /// The goals column with its gap.
    static let goalsColumnWidth = Layout.goalsWidth + Layout.gap

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.lg) {
            SupervisorPageHeader(model: model, columns: columns)
                .padding(.top, Metrics.contentInset)
                .padding(.horizontal, Metrics.contentInset - Layout.inset)
            HStack(alignment: .top, spacing: 0) {
                goalsSlot
                SupervisorPanel(model: model, panel: model.supervisorPanel, isDocked: true, maxContentWidth: Layout.messageMaxWidth)
                    .frame(minWidth: Layout.chatMinWidth, maxWidth: .infinity)
                    .environment(\.conversationWidthChange, goals.widthChange(narrowingBy: Self.goalsColumnWidth))
                    // A click on the thread or its composer puts away what is over it.
                    .simultaneousGesture(TapGesture().onEnded(closeOverlays))
                    .onChange(of: model.supervisorPanel.isFocused) { _, focused in composerFocused(focused) }
                if columns.feed == .column {
                    feedColumn
                        .frame(width: Layout.feedWidth)
                        .padding(.leading, Layout.gap)
                }
            }
            .overlay(alignment: .topLeading) {
                if columns.goals == .overlay {
                    overlayLayer(goalsColumn, width: Layout.goalsWidth)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
            }
            .overlay(alignment: .topTrailing) {
                if columns.feed == .overlay {
                    overlayLayer(feedColumn, width: Layout.feedWidth)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .coordinateSpace(.named(Self.space))
            .onPreferenceChange(ComposerTopKey.self) { composerTop = $0 }
            .animation(Self.animation(reduceMotion: reduceMotion), value: Self.overlays(columns))
        }
        .padding(.horizontal, Layout.inset)
        .padding(.bottom, Metrics.windowInset)
        .clipped()
        .onChange(of: GoalsChange(open: columns.goals == .column, width: width), goalsChanged)
    }

    /// A column over the thread's edge: a floating layer that ends above the composer, so the
    /// field being typed in is never covered; its cards draw no frame of their own.
    private func overlayLayer(_ column: some View, width: CGFloat) -> some View {
        column
            .environment(\.cardsAreBorderless, true)
            .padding(Metrics.md)
            .frame(width: width + 2 * Metrics.md)
            .flatLayer(RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous), fill: Layers.sheet, floating: true)
            .frame(height: Self.overlayHeight(composerTop: composerTop), alignment: .top)
    }

    /// The overlay's height: down to a gap above the composer; unmeasured, the column's own.
    static func overlayHeight(composerTop: CGFloat?) -> CGFloat? {
        composerTop.map { max(0, $0 - Metrics.sm) }
    }

    func closeOverlays() {
        model.closeSupervisorOverlays()
    }

    /// The composer took the keyboard (a click in it): what is over the thread goes.
    func composerFocused(_ focused: Bool) {
        if focused { model.closeSupervisorOverlays() }
    }

    /// The goals column at its full width, at the trailing edge of a slot whose width moves;
    /// inert while it closes, gone once closed (`SessionsBoard.listColumn`'s way).
    @ViewBuilder private var goalsSlot: some View {
        if SessionsBoard.isListBuilt(goals) {
            goalsColumn
                .frame(width: Layout.goalsWidth)
                .padding(.trailing, Layout.gap)
                .frame(width: goals.isOpen ? Self.goalsColumnWidth : 0, alignment: .trailing)
                .clipped()
                .opacity(goals.isOpen ? 1 : 0)
                .modifier(Inert(isInert: !SessionsBoard.listTakesInput(goals)))
        }
    }

    /// Whether the goals column is a column, and the page's width then.
    struct GoalsChange: Equatable {
        let open: Bool
        let width: CGFloat
    }

    /// The goals column came or went: animated after a toggle, at once after a resize.
    func goalsChanged(_ old: GoalsChange, _ new: GoalsChange) {
        guard old.open != new.open else { return }
        PanelMotion.move($goals, to: new.open, animation: Self.goalsAnimation(old, new, reduceMotion: reduceMotion))
    }

    /// The sidebar's spring after a toggle; none after a resize or under Reduce Motion.
    static func goalsAnimation(_ old: GoalsChange, _ new: GoalsChange, reduceMotion: Bool) -> Animation? {
        old.width == new.width ? PanelMotion.animation(reduceMotion: reduceMotion) : nil
    }

    /// The tabs, then goals or memory.
    private var goalsColumn: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            if model.hostServesAssistant {
                SupervisorPageTabs(model: model)
            }
            ScrollView {
                main.padding(.bottom, Metrics.xl)
            }
            .scrollIndicators(.never)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var feedColumn: some View {
        ScrollView {
            SuggestionsFeed(model: model, store: model.suggestions)
                .padding(.bottom, Metrics.xl)
        }
        .scrollIndicators(.never)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    /// Goals or memory; neither without a host that serves the assistant.
    @ViewBuilder private var main: some View {
        if !model.hostServesAssistant {
            DashboardCard(title: "Goals", note: nil) {
                Text(verbatim: Self.olderHostText)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
            }
        } else {
            switch model.supervisorPage.tab {
            case .goals:
                PageCard(padding: Metrics.md) { BoardView(model: model, projectPath: nil, isCompact: true) }
            case .memory:
                PageCard(padding: Metrics.md) { MemoryView(model: model) }
            }
        }
    }

    /// What the overlays' animation follows: whether each column is over the thread.
    static func overlays(_ columns: SupervisorPageLayout.Columns) -> [Bool] {
        [columns.goals == .overlay, columns.feed == .overlay]
    }

    /// A column over the thread: a short ease with no bounce; none under Reduce Motion.
    static func animation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : columnEase
    }

    static let columnEase = Animation.easeInOut(duration: 0.2)

    static let olderHostText = "The Studio's Octopod has no goals board yet. Update it to plan goals and edit the Supervisor's memory here."
}

/// A flat card like the Dashboard's, for a column that draws its own header.
/// Inside a layer with its own frame (`cardsAreBorderless`) it draws none.
struct PageCard<Content: View>: View {
    var padding: CGFloat = Metrics.cardPadding
    @ViewBuilder let content: Content
    @Environment(\.cardsAreBorderless) private var borderless

    var body: some View {
        content.modifier(CardFrame(padding: padding, borderless: borderless))
    }
}

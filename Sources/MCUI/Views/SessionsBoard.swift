import MCProtocol
import SwiftUI

/// Sessions grouped by project, the list beside the open session. The list shows by
/// default; only the session header's list button hides it (then the session takes its
/// room), and leaving the area brings it back.
///
/// Each session gets its own session view (`.id`): one view reused for the next session
/// carried its state over (W4-FIX bug 2), so the ended conversation's rows animated out
/// inside the next session's list, with its scroll position, the composer's text view
/// (and undo history), slash suggestions and open panels.
///
/// Hiding or showing the list keeps that one view (FEEL1): it sits in the same place of the
/// same tree either way. The list's column changes width with `PanelMotion`, so the session's
/// leading edge moves a little on each frame while its trailing edge, its top and its
/// composer stay put; its conversation keeps its text width until the move settles. The
/// list rides out with the session's edge, fading and clipped to its column, inert from the
/// first frame, and leaves the tree once hidden. The header stays.
struct SessionsBoard: View {
    @Bindable var model: AppModel
    let host: HostAddress?

    /// The gap between the list and the session.
    static let listGap: CGFloat = Metrics.lg
    /// The list's column, with its gap, while it shows.
    static let listColumnWidth: CGFloat = Metrics.sessionListWidth + listGap

    /// When the last switch faded: a switch during that fade happens at once.
    @State private var fade = SessionSwitchFade()
    /// The list as drawn: open or closed, and moving.
    @State private var panel: PanelMotion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// A panel further out (the sidebar's slot) is moving.
    @Environment(\.conversationWidthChange) private var outerChange
    @Environment(\.renderProbe) private var probe

    init(model: AppModel, host: HostAddress?) {
        self.model = model
        self.host = host
        _panel = State(initialValue: PanelMotion(isOpen: Self.showsList(model)))
    }

    var body: some View {
        let _ = probe?.note(.sessionsBoard)
        board
            // Only another session cross-fades; the list shown or hidden moves its column.
            .animation(fade.animation(at: model.clock(), reduceMotion: reduceMotion), value: model.shownSession?.id)
            .onChange(of: model.shownSession?.id, switched)
            .onChange(of: Self.showsList(model), listChanged)
    }

    func switched() {
        fade = fade.switched(at: model.clock())
        // Nothing stays over the next session's conversation.
        model.closeInspectorOverlay()
    }

    /// The list shows unless it was hidden with a session open.
    static func showsList(_ model: AppModel) -> Bool {
        model.isSessionListShown || model.shownSession == nil
    }

    func listChanged() {
        PanelMotion.move($panel, to: Self.showsList(model), animation: PanelMotion.animation(reduceMotion: reduceMotion))
    }

    private var board: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            AreaHeader(model: model, title: "Sessions", isCompact: true) {
                Text(verbatim: Self.subtitle(total: model.sessions.count, waiting: model.waitingCount))
                    .foregroundStyle(Palette.textSecondary)
            }
            if model.sessionRows.isEmpty, model.shownSession == nil {
                if model.query.isEmpty {
                    EmptyStates.noSessions
                } else {
                    EmptyStates.noMatches
                }
            } else {
                HStack(alignment: .top, spacing: 0) {
                    listColumn
                    sessionSlot
                }
            }
        }
        .padding(.horizontal, Metrics.contentInset)
        .padding(.vertical, Metrics.lg)
        .clipped()
        .environment(
            \.conversationWidthChange,
            PanelMotion.combined(outerChange, panel.widthChange(narrowingBy: Self.listColumnWidth)))
    }

    /// The list at its full width always (it never wraps or squeezes), at the trailing edge
    /// of a column whose width moves: it rides with the session's edge, fades, and is cut
    /// only by its own column. Inert while it closes; gone once closed.
    @ViewBuilder private var listColumn: some View {
        let open = panel.isOpen
        if Self.isListBuilt(panel) {
            list
                .frame(width: Metrics.sessionListWidth)
                .padding(.trailing, Self.listGap)
                .frame(width: open ? Self.listColumnWidth : 0, alignment: .trailing)
                .clipped()
                .opacity(open ? 1 : 0)
                .modifier(Inert(isInert: !Self.listTakesInput(panel)))
        }
    }

    /// The list is in the tree while open and while it closes; once closed it is gone, so it
    /// neither redraws for the model's changes nor sits in the focus loop.
    static func isListBuilt(_ panel: PanelMotion) -> Bool {
        panel.isOpen || panel.isMoving
    }

    /// Only an open list takes clicks, the keyboard's focus and VoiceOver: from the first
    /// frame of its closing it is `Inert` (disabled, so a focused row loses the focus).
    static func listTakesInput(_ panel: PanelMotion) -> Bool {
        panel.isOpen
    }

    @ViewBuilder private var sessionSlot: some View {
        if let session = model.shownSession {
            // Takes the room beside the list without being measured for it (`FillLayout`).
            SessionView(model: model, session: session, host: host)
                .id(session.id)
                .fillsProposal()
        } else {
            EmptyStates.pickSession
        }
    }

    /// Grouped by project, each under a small header (badge and name); every session is
    /// its own flat card.
    private var list: some View {
        let selectedId = model.selection.sessionId
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.xs + 2) {
                ForEach(model.sessionGroups) { group in
                    SessionGroupHeader(model: model, group: group)
                        .padding(.top, Metrics.lg)
                    ForEach(group.sessions) { row in
                        SessionRow(model: model, row: row, isSelected: row.id == selectedId, showsProject: false)
                    }
                }
            }
        }
        .scrollIndicators(.never)
    }

    static func subtitle(total: Int, waiting: Int) -> String {
        let sessions = total == 1 ? "1 session" : "\(total) sessions"
        return waiting == 0 ? sessions : sessions + " · \(waiting) waiting on you"
    }
}

/// A project's header in the sessions list: its badge, its name and how many sessions.
struct SessionGroupHeader: View {
    let model: AppModel
    let group: SessionGroup

    var body: some View {
        HStack(spacing: Metrics.sm) {
            ProjectBadge(logos: model.logos, projectPath: group.id, name: group.name, size: 16)
            Text(verbatim: group.name)
                .font(Typography.bodyEmphasis)
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
            Spacer(minLength: Metrics.sm)
            Text(verbatim: "\(group.sessions.count)")
                .font(Typography.numeric)
                .foregroundStyle(Palette.textTertiary)
        }
        .padding(.horizontal, Metrics.xs)
        .accessibilityElement(children: .combine)
    }
}

import MCProtocol
import SwiftUI

/// Sessions grouped by project, the list beside the open session. The list shows by
/// default; only the header's list button hides it (then the session fills the area), and
/// leaving the area brings it back.
///
/// Each session gets its own session view (`.id`): one view reused for the next session
/// carried its state over (W4-FIX bug 2), so the ended conversation's rows animated out
/// inside the next session's list, with its scroll position, the composer's text view
/// (and undo history), slash suggestions and open panels.
///
/// Hiding or showing the list keeps that one view (FEEL1): it sits in the same place of the
/// same tree either way, takes its new frame at once and slides there (`SlideIntoPlace`),
/// so its conversation keeps its row and its follow state. The list stays built (and keeps
/// its own scroll) and fades; the header fades in place. Nothing is cut mid-letter.
struct SessionsBoard: View {
    @Bindable var model: AppModel
    let host: HostAddress?

    /// The inset around an open session, tighter than a list's.
    static let sessionInset: CGFloat = Metrics.lg
    /// The gap between the list and the session.
    static let listGap: CGFloat = Metrics.lg
    /// The gap under the header.
    static let headerGap: CGFloat = Metrics.xl

    /// When the last switch faded: a switch during that fade happens at once.
    @State private var fade = SessionSwitchFade()
    /// The header's height with its gap, measured while it shows, for the session's slide.
    @State private var headerHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        board
            // Only another session cross-fades; the list shown or hidden slides instead.
            .animation(fade.animation(at: model.clock(), reduceMotion: reduceMotion), value: model.shownSession?.id)
            .onChange(of: model.shownSession?.id, switched)
    }

    func switched() {
        fade = fade.switched(at: model.clock())
    }

    /// The list shows unless it was hidden with a session open.
    var showsList: Bool {
        model.isSessionListShown || model.shownSession == nil
    }

    /// How far the session moves from the whole area to its place beside the list.
    static func sessionTravel(headerHeight: CGFloat) -> CGSize {
        let inset = Metrics.contentInset - sessionInset
        return CGSize(width: inset + Metrics.sessionListWidth + listGap, height: inset + headerHeight)
    }

    private var board: some View {
        let shows = showsList
        let motion = Motion.sidebar(reduceMotion: reduceMotion)
        return VStack(alignment: .leading, spacing: 0) {
            if shows {
                header
                    .padding(.bottom, Self.headerGap)
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { headerHeight = $0 }
                    .transition(.opacity.animation(motion))
            }
            if model.sessionRows.isEmpty, model.shownSession == nil {
                if model.query.isEmpty {
                    EmptyStates.noSessions
                } else {
                    EmptyStates.noMatches
                }
            } else {
                HStack(alignment: .top, spacing: 0) {
                    listColumn(shows: shows, motion: motion)
                    sessionSlot
                        .slidesIntoPlace(
                            isOpen: shows, delta: Self.sessionTravel(headerHeight: headerHeight), animation: motion)
                }
            }
        }
        .padding(shows ? Metrics.contentInset : Self.sessionInset)
    }

    private var header: some View {
        AreaHeader(model: model, title: "Sessions") {
            Text(verbatim: Self.subtitle(total: model.sessions.count, waiting: model.waitingCount))
                .foregroundStyle(Palette.textSecondary)
        }
    }

    /// The list at its full width always (it never wraps or squeezes); while hidden it
    /// takes no room, fades and takes no clicks, drawn under the session sliding over it.
    private func listColumn(shows: Bool, motion: Animation?) -> some View {
        list
            .frame(width: Metrics.sessionListWidth)
            .padding(.trailing, Self.listGap)
            .frame(width: shows ? Metrics.sessionListWidth + Self.listGap : 0, alignment: .leading)
            .animation(motion) { $0.opacity(shows ? 1 : 0) }
            .allowsHitTesting(shows)
            .accessibilityHidden(!shows)
    }

    @ViewBuilder private var sessionSlot: some View {
        if let session = model.shownSession {
            SessionView(model: model, session: session, host: host)
                .id(session.id)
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

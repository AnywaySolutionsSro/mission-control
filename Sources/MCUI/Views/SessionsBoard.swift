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
struct SessionsBoard: View {
    @Bindable var model: AppModel
    let host: HostAddress?

    /// The inset around an open session, tighter than a list's.
    static let sessionInset: CGFloat = Metrics.lg

    /// When the last switch faded: a switch during that fade happens at once.
    @State private var fade = SessionSwitchFade()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        content
            // Only another session cross-fades; the list shown or hidden does not.
            .animation(fade.animation(at: model.clock(), reduceMotion: reduceMotion), value: model.shownSession?.id)
            .onChange(of: model.shownSession?.id, switched)
    }

    @ViewBuilder private var content: some View {
        if let session = model.shownSession, !model.isSessionListShown {
            SessionView(model: model, session: session, host: host)
                .id(session.id)
                .padding(Self.sessionInset)
        } else {
            board
        }
    }

    func switched() {
        fade = fade.switched(at: model.clock())
    }

    private var board: some View {
        VStack(alignment: .leading, spacing: Metrics.xl) {
            AreaHeader(model: model, title: "Sessions") {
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
                HStack(alignment: .top, spacing: Metrics.lg) {
                    list.frame(width: Metrics.sessionListWidth)
                    if let session = model.shownSession {
                        SessionView(model: model, session: session, host: host)
                            .id(session.id)
                    } else {
                        EmptyStates.pickSession
                    }
                }
            }
        }
        .padding(Metrics.contentInset)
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

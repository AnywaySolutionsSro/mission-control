import MCProtocol
import SwiftUI

/// Sessions grouped by project. While a session is open its view fills the area and the
/// list folds away: the sidebar's rail of session tiles is the quick switcher, and the
/// header's list button brings the full list back beside the session.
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

    var body: some View {
        if let session = model.shownSession, !model.isSessionListShown {
            SessionView(model: model, session: session, host: host)
                .id(session.id)
                .padding(Self.sessionInset)
        } else {
            board
        }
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

    private var list: some View {
        let selectedId = model.selection.sessionId
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.xs) {
                ForEach(model.sessionGroups) { group in
                    SectionLabel(title: group.name)
                        .padding(.top, Metrics.md)
                        .padding(.horizontal, Metrics.md)
                    ForEach(group.sessions) { row in
                        SessionRow(model: model, row: row, isSelected: row.id == selectedId)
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

import MCProtocol
import SwiftUI

/// Sessions grouped by project. While a session is open its view fills the area and the
/// list folds into the session rail; the rail's button brings the full list back beside it.
struct SessionsBoard: View {
    @Bindable var model: AppModel
    let host: HostAddress?

    /// The inset around an open session (as in the mockup), tighter than a list's.
    static let sessionInset: CGFloat = Metrics.md + 2

    var body: some View {
        if let session = model.shownSession, !model.isSessionListShown {
            HStack(alignment: .top, spacing: Self.sessionInset) {
                SessionRail(
                    sessions: model.sessionRows,
                    selectedID: model.selection.sessionId,
                    onSelect: model.select(session:),
                    onShowList: model.showSessionList
                )
                SessionView(model: model, session: session, host: host)
            }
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

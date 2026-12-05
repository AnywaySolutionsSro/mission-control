import Foundation
import MCProtocol

/// One number at the top of Home: "3 · Waiting on you".
public struct HomeStat: Identifiable, Equatable, Sendable {
    public enum Tone: Equatable, Sendable {
        case calm, signal, accent
    }

    public let id: String
    public let title: String
    public let value: String
    public let tone: Tone
}

/// A session on Home: its row, and the latest thing it did in one line.
public struct HomeSessionLine: Identifiable, Equatable, Sendable {
    public let row: SessionRowModel
    /// The conversation's latest line when it is held here, else the task, else a calm default.
    public let activity: String

    public var id: String { row.id }
}

/// The sessions of one project, for Home.
public struct HomeSessionGroup: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let sessions: [HomeSessionLine]
}

/// A project on Home: its name, how many sessions run in it, whether any waits on you, and
/// the sessions whose ports it shows.
public struct HomeProjectRow: Identifiable, Equatable, Sendable {
    /// The project's path (raw, as the host sent it).
    public let id: String
    public let name: String
    public let sessionIds: [String]
    public let isWaiting: Bool

    /// "2 sessions", "1 session" or "no sessions".
    public var sessionsLabel: String {
        switch sessionIds.count {
        case 0: "no sessions"
        case 1: "1 session"
        default: "\(sessionIds.count) sessions"
        }
    }
}

/// What Home shows, derived from what the model holds (see `AppModel.home`): the counts, the
/// sessions by project with their latest line, the usage meters (the Dashboard's) and the
/// projects. The decision and question cards themselves are the model's `cards`.
public struct HomeModel: Equatable, Sendable {
    public enum Limits {
        public static let activity = 140
        /// Projects shown (each keeps its Git facts fresh while on screen).
        public static let projects = 8
    }

    public static let idleActivity = "No activity yet"

    public let stats: [HomeStat]
    public let groups: [HomeSessionGroup]
    public let usage: [MeterModel]
    public let projects: [HomeProjectRow]
    public let approvalCount: Int
    public let questionCount: Int

    /// Nothing waits on the user and no session runs.
    public var isQuiet: Bool { approvalCount + questionCount == 0 && groups.isEmpty }

    static func make(
        cards: [DecisionCardModel], groups: [SessionGroup], projects: [SidebarProject], usage: [MeterModel],
        activity: (String) -> String?
    ) -> HomeModel {
        let questions = cards.filter { $0.question != nil }.count
        let approvals = cards.count - questions
        let lines = groups.map { group in
            HomeSessionGroup(id: group.id, name: group.name, sessions: group.sessions.map { line($0, activity: activity($0.id)) })
        }
        let sessions = groups.flatMap(\.sessions)
        let working = sessions.filter { $0.status == .working }.count
        let projectRows = projectRows(projects)
        let stats = [
            HomeStat(id: "approvals", title: "Approvals", value: "\(approvals)", tone: approvals > 0 ? .signal : .calm),
            HomeStat(id: "questions", title: "Questions", value: "\(questions)", tone: questions > 0 ? .signal : .calm),
            HomeStat(id: "sessions", title: "Sessions", value: "\(sessions.count)", tone: .calm),
            HomeStat(id: "working", title: "Working", value: "\(working)", tone: working > 0 ? .accent : .calm),
            HomeStat(id: "projects", title: "Projects", value: "\(projects.count)", tone: .calm),
        ]
        return HomeModel(
            stats: stats, groups: lines, usage: usage, projects: projectRows, approvalCount: approvals, questionCount: questions)
    }

    static func line(_ row: SessionRowModel, activity: String?) -> HomeSessionLine {
        let latest = activity.map { CardText.plain($0, maxLength: Limits.activity) }.flatMap { $0.isEmpty ? nil : $0 }
        return HomeSessionLine(row: row, activity: latest ?? (row.task.isEmpty ? idleActivity : row.task))
    }

    /// Projects with sessions first (waiting ones before them), then by name; at most `Limits.projects`.
    static func projectRows(_ projects: [SidebarProject]) -> [HomeProjectRow] {
        let rows = projects.map { project in
            HomeProjectRow(id: project.id, name: project.name, sessionIds: project.sessions.map(\.id), isWaiting: project.isWaiting)
        }
        let ordered = rows.enumerated().sorted { a, b in
            let rank = { (row: HomeProjectRow) in (row.isWaiting ? 0 : 1, row.sessionIds.isEmpty ? 1 : 0) }
            let (ra, rb) = (rank(a.element), rank(b.element))
            return ra != rb ? ra < rb : a.offset < b.offset
        }
        return Array(ordered.map(\.element).prefix(Limits.projects))
    }

    /// The latest line of a conversation: what the assistant last said, or the last tool it ran.
    static func latestActivity(_ rows: [TimelineRow]) -> String? {
        for row in rows.reversed() {
            switch row {
            case .assistant(_, _, let text):
                return text
            case .tools(_, let calls):
                if let call = calls.last {
                    return call.summary.isEmpty ? call.name : call.name + " " + call.summary
                }
            case .user, .notice:
                continue
            }
        }
        return nil
    }
}

/// Home: the landing page (⌘0). Codex's limits come with the Studio's health, so Home
/// watches health as the Dashboard does (`AppModel+Dashboard`).
extension AppModel {
    /// Home as it reads now.
    public var home: HomeModel {
        HomeModel.make(
            cards: cards, groups: sessionGroups, projects: sidebarProjects, usage: dashboard.usage,
            activity: { [timelines] id in timelines[id].flatMap { HomeModel.latestActivity($0.visibleRows) } })
    }

    /// Home is on screen (no project page over it).
    public var isShowingHome: Bool {
        selection.area == .home && !isShowingProject
    }
}

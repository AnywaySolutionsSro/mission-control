import Foundation

/// When the supervisor proposes ideas by itself (spec §17.2, ruling R39): at most once a day
/// per project, only for a project that is active (a session or a commit in the last 7 days)
/// and whose HEAD differs from the one the last scheduled ideas run saw, and only while the
/// day's scheduled spending leaves room for a whole run under the daily ceiling. Pure: the
/// service gathers the facts (`SupervisorService+Scheduled`).
enum ScheduledIdeasPolicy {
    /// What all scheduled supervisor work may spend in one calendar day.
    static let dailyCeilingUSD = 1.50
    /// Ideas one scheduled run keeps.
    static let maxIdeas = 3
    /// The shortest time between two ideas runs of one project.
    static let minInterval: TimeInterval = 86_400
    /// A project is active when its last session activity or commit is this recent.
    static let activeWithin: TimeInterval = 7 * 86_400
    /// A project read and found not due is read again no sooner than this.
    static let lookAgainAfter: TimeInterval = 3600

    /// One project as the service read it. `nil` means unknown, which is never due.
    struct Project: Equatable, Sendable {
        let path: String
        /// The commit HEAD names now.
        let head: String?
        /// The HEAD the last scheduled ideas run saw.
        let lastIdeasHead: String?
        /// When the project's last ideas run (of any origin) started.
        let lastIdeasAt: Date?
        /// The latest of its sessions' activity and its last commit. A time after `now` is unknown.
        let lastActivity: Date?
    }

    /// The paths of the due projects, least recently run first (never run before all),
    /// ties by path. None when the day's spending plus one scheduled run's cap would pass
    /// the ceiling, or when the spending is not a usable number.
    static func due(_ projects: [Project], spentTodayUSD: Double, now: Date) -> [String] {
        guard hasRoom(spentTodayUSD: spentTodayUSD) else { return [] }
        return projects.filter { isDue($0, now: now) }
            .sorted { ($0.lastIdeasAt ?? .distantPast, $0.path) < ($1.lastIdeasAt ?? .distantPast, $1.path) }
            .map(\.path)
    }

    /// Whether the project, as read, is due now (the spending aside).
    static func isDue(_ project: Project, now: Date) -> Bool {
        guard let head = project.head, head != project.lastIdeasHead,
              !ranRecently(project.lastIdeasAt, now: now),
              let activity = project.lastActivity
        else { return false }
        return activity <= now && now.timeIntervalSince(activity) <= activeWithin
    }

    /// Whether one more scheduled run, at its whole cap, fits under the daily ceiling. A
    /// spending that is not a finite, non-negative number leaves no room.
    static func hasRoom(spentTodayUSD: Double) -> Bool {
        guard spentTodayUSD.isFinite, spentTodayUSD >= 0 else { return false }
        return spentTodayUSD + SupervisorRunKind.ideas.runCapUSD(.scheduled) <= dailyCeilingUSD
    }

    /// Whether the project had an ideas run less than `minInterval` ago (one in the future counts).
    static func ranRecently(_ lastIdeasAt: Date?, now: Date) -> Bool {
        guard let lastIdeasAt else { return false }
        return now.timeIntervalSince(lastIdeasAt) < minInterval
    }
}

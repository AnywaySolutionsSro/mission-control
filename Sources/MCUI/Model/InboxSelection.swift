import Foundation

/// The areas of the main window, in `⌘0`–`⌘5` order. Home (`⌘0`) is the landing page; the
/// Supervisor page (`⌘4`) is the assistant's own: goals, its thread and its feed.
public enum AppArea: Int, CaseIterable, Sendable, Identifiable {
    case home = 0
    case inbox = 1
    case sessions = 2
    case decided = 3
    case supervisor = 4
    case dashboard = 5

    public var id: Int { rawValue }

    var title: String {
        switch self {
        case .home: "Home"
        case .inbox: "Inbox"
        case .sessions: "Sessions"
        case .decided: "Decided for you"
        case .supervisor: "Supervisor"
        case .dashboard: "Dashboard"
        }
    }

    var symbol: String {
        switch self {
        case .home: "house"
        case .inbox: "tray.full"
        case .sessions: "square.stack.3d.up"
        case .decided: "checkmark.seal"
        case .supervisor: "sparkles"
        case .dashboard: "gauge.with.dots.needle.33percent"
        }
    }
}

/// What the user is looking at: an area, plus the selected card and session, and the
/// project page open over the area, if any.
public struct InboxSelection: Equatable, Sendable {
    public var area: AppArea
    public var decisionId: UUID?
    public var sessionId: String?
    /// The project whose page covers the area (see `AppModel+ProjectPage`).
    public var projectPath: String?
    /// The decision the user picked on a supervisor's review card (spec §8.5): while it is
    /// the selected one, it is approved once only, by click or by key. Nil otherwise.
    public var onceOnlyDecisionId: UUID?
    /// The request a reply begun on a review card denies (`beginReply(onReviewOf:)`), kept
    /// with the reply whatever the selection becomes. Nil for any other reply.
    public var reviewReplyId: UUID?

    public init(area: AppArea = .inbox, decisionId: UUID? = nil, sessionId: String? = nil, projectPath: String? = nil) {
        self.area = area
        self.decisionId = decisionId
        self.sessionId = sessionId
        self.projectPath = projectPath
    }
}

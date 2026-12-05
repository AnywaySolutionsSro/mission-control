import CoreGraphics

/// The Supervisor page's columns (LAY1), left to right: goals or memory (narrow, can be
/// hidden), the thread (the main column) and the suggestions feed. Every number the page lays
/// itself out by is here, and `columns(width:state:)` decides from the page's width alone.
public enum SupervisorPageLayout {
    /// The goals or memory column.
    public static let goalsWidth: CGFloat = 288
    /// The suggestions column.
    public static let feedWidth: CGFloat = 432
    /// The thread never gets narrower than this.
    public static let chatMinWidth: CGFloat = 520
    /// The thread's messages and composer are at most this wide, centred in a wider column.
    public static let messageMaxWidth: CGFloat = 760
    /// Under this page width the goals column is hidden; its toggle shows it over the thread.
    public static let goalsColumnMinPageWidth: CGFloat = 1_300
    /// Under this page width the feed is hidden too; its toggle shows it over the thread.
    public static let feedColumnMinPageWidth: CGFloat = 1_000
    /// Between the columns.
    public static let gap: CGFloat = 16
    /// On each side of the page.
    public static let inset: CGFloat = 10

    /// Where a side column is.
    public enum Placement: Equatable, Sendable {
        /// A column of its own beside the thread.
        case column
        /// Over the thread's edge, without moving it.
        case overlay
        case hidden

        public var isShown: Bool { self != .hidden }
    }

    /// The page's columns at one width.
    public struct Columns: Equatable, Sendable {
        public let goals: Placement
        public let feed: Placement
        /// The thread's column.
        public let chatWidth: CGFloat
    }

    /// The columns of a page `width` wide. A wide page shows goals unless the user hid them;
    /// a narrower one shows them only while asked for, over the thread. The feed is a column
    /// down to `feedColumnMinPageWidth`, then shown only while asked for, over the thread.
    public static func columns(width: CGFloat, state: SupervisorColumnsState) -> Columns {
        let goals: Placement =
            hasGoalsColumn(width: width)
            ? (state.goalsCollapsed ? .hidden : .column) : (state.goalsOverlay ? .overlay : .hidden)
        let feed: Placement = hasFeedColumn(width: width) ? .column : (state.feedOverlay ? .overlay : .hidden)
        var taken = 2 * inset
        if goals == .column { taken += goalsWidth + gap }
        if feed == .column { taken += feedWidth + gap }
        return Columns(goals: goals, feed: feed, chatWidth: max(chatMinWidth, width - taken))
    }

    /// The page is wide enough for the goals column beside the thread and the feed.
    public static func hasGoalsColumn(width: CGFloat) -> Bool {
        width >= goalsColumnMinPageWidth
    }

    /// The page is wide enough for the feed beside the thread.
    public static func hasFeedColumn(width: CGFloat) -> Bool {
        width >= feedColumnMinPageWidth
    }
}

/// What the user asked of the page's side columns: goals hidden on a wide page (kept across
/// launches), and goals or the feed shown over the thread on a narrower one (for this visit).
public struct SupervisorColumnsState: Equatable, Sendable {
    /// A column that can show over the thread.
    public enum Side: Equatable, Sendable {
        case goals, feed
    }

    public var goalsCollapsed = false
    public var goalsOverlay = false
    public var feedOverlay = false
    /// The column last shown over the thread: Escape puts it away first.
    public var lastOpened: Side?

    public init(goalsCollapsed: Bool = false, goalsOverlay: Bool = false, feedOverlay: Bool = false) {
        self.goalsCollapsed = goalsCollapsed
        self.goalsOverlay = goalsOverlay
        self.feedOverlay = feedOverlay
    }
}

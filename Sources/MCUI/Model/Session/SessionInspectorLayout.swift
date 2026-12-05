import CoreGraphics

/// The open session's widths (SES1): where its inspector goes and how much of the header's
/// line fits. Every number the session lays itself out by is here, and each answer comes
/// from a width alone, so nothing is measured to decide it.
public enum SessionInspectorLayout {
    /// The inspector's column, and its overlay on a narrow session.
    public static let width: CGFloat = 300
    /// Between the conversation and the inspector's column.
    public static let gap: CGFloat = 16
    /// The column with its gap: how much narrower the conversation is while it shows.
    public static let columnTravel: CGFloat = width + gap
    /// From this window width the inspector is a column beside the conversation; under it,
    /// it shows over the conversation's trailing edge. The window's width, not the session's:
    /// hiding the sessions list or pinning the sidebar moves the session's leading edge only,
    /// so neither ever brings the column in or takes it out mid-glide. At this width, with the
    /// sidebar pinned and the list shown, the conversation keeps 520 pt.
    public static let columnMinWindowWidth: CGFloat = 1_440

    /// Where the inspector is.
    public enum Placement: Equatable, Sendable {
        /// A column of its own beside the conversation.
        case column
        /// Over the conversation's trailing edge, without moving it.
        case overlay
        case hidden

        public var isShown: Bool { self != .hidden }
    }

    /// The window is wide enough for the inspector's column.
    public static func isWide(window width: CGFloat) -> Bool {
        width >= columnMinWindowWidth
    }

    /// The inspector of a session `isWide` or not: a wide session shows the column unless the
    /// user hid it; a narrow one shows it only while asked for, over the conversation.
    public static func placement(isWide: Bool, state: SessionInspectorState) -> Placement {
        if isWide {
            return state.isShown ? .column : .hidden
        }
        return state.isOverlaid ? .overlay : .hidden
    }
}

/// What the user asked of the inspector: shown on a wide session (kept across launches), and
/// shown over the conversation of a narrow one (until the session changes).
public struct SessionInspectorState: Equatable, Sendable {
    public var isShown = true
    public var isOverlaid = false

    public init(isShown: Bool = true, isOverlaid: Bool = false) {
        self.isShown = isShown
        self.isOverlaid = isOverlaid
    }
}

/// How much of the session header's one line fits at a width (SES1). Each step down moves a
/// group of facts from the line into the "…" menu, so the line never wraps and never cuts a
/// button: first the model and context, then the project and branch, then the agent and the
/// permission mode, and last the words on Interrupt and End session (their icons stay). The
/// name, the status, Interrupt, the inspector's button, "…" and End session always stay.
public enum SessionHeaderFit: Int, Comparable, CaseIterable, Sendable {
    /// Name, status and the buttons as icons.
    case tight
    /// Name, status and the buttons with their words.
    case minimal
    /// Plus the agent and the permission mode.
    case chips
    /// Plus the project and its branch.
    case project
    /// Everything: plus the model and the context used.
    case full

    /// The header widths from which each fit is used.
    static let thresholds: [(fit: SessionHeaderFit, minWidth: CGFloat)] = [
        (.full, 1_310), (.project, 1_080), (.chips, 740), (.minimal, 650),
    ]

    /// What the tight line needs: the narrowest session, in the narrowest window (960 pt)
    /// with the sidebar pinned and the sessions list shown, is 356 pt.
    public static let tightMinWidth: CGFloat = 356

    /// The fit for a header `width` wide.
    public static func of(width: CGFloat) -> SessionHeaderFit {
        thresholds.first { width >= $0.minWidth }?.fit ?? .tight
    }

    public var labelsButtons: Bool { self >= .minimal }
    public var showsChips: Bool { self >= .chips }
    public var showsProject: Bool { self >= .project }
    public var showsModel: Bool { self == .full }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// What the session view learns from its frame: the header's fit (from its own width) and
/// whether the inspector can be a column (from the window's). Equal for most widths, so a
/// width that moves (a panel gliding) changes nothing until a threshold is crossed.
public struct SessionWidthClass: Equatable, Sendable {
    public let fit: SessionHeaderFit
    public let isWide: Bool

    public init(width: CGFloat, windowWidth: CGFloat) {
        fit = SessionHeaderFit.of(width: width)
        isWide = SessionInspectorLayout.isWide(window: windowWidth)
    }

    public init(fit: SessionHeaderFit, isWide: Bool) {
        self.fit = fit
        self.isWide = isWide
    }
}

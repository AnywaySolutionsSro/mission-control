import CoreGraphics

/// Spacing, radii and sizes on a 4-point grid.
public enum Metrics {
    public static let xxs: CGFloat = 2
    public static let xs: CGFloat = 4
    public static let sm: CGFloat = 8
    public static let md: CGFloat = 12
    public static let lg: CGFloat = 16
    public static let xl: CGFloat = 20
    public static let xxl: CGFloat = 28

    public static let windowInset: CGFloat = 10
    public static let contentInset: CGFloat = 28
    public static let sidebarWidth: CGFloat = 232
    /// The collapsed sidebar: one column of icons.
    public static let sidebarRailWidth: CGFloat = 68
    /// An icon tile in the rail (the rail less its padding).
    public static let sidebarRailItem: CGFloat = sidebarRailWidth - 2 * md
    /// The icon column, the same in the rail and the full sidebar.
    public static let sidebarIconWidth: CGFloat = 20
    public static let sessionListWidth: CGFloat = 300
    public static let sheetWidth: CGFloat = 460
    public static let menuBarWidth: CGFloat = 340

    public static let panelRadius: CGFloat = 20
    /// The session view's big flat layers: rail, Now card, composer.
    public static let layerRadius: CGFloat = 22
    /// The bubble corner that points at its speaker.
    public static let bubbleTailRadius: CGFloat = 6
    public static let cardRadius: CGFloat = 16
    public static let tileRadius: CGFloat = 12
    public static let wellRadius: CGFloat = 9
    public static let rowRadius: CGFloat = 9

    public static let cardPadding: CGFloat = 20
    public static let accentWidth: CGFloat = 3
    public static let pillHeight: CGFloat = 32
    public static let controlHeight: CGFloat = 30
    public static let keycapSize: CGFloat = 16
    public static let dotSize: CGFloat = 6
    public static let tileWidth: CGFloat = 216
    public static let stripHeight: CGFloat = 86
    public static let searchWidth: CGFloat = 260
    public static let glowRadius: CGFloat = 18
    /// The opened well scrolls beyond this height.
    public static let fullDetailHeight: CGFloat = 320
}

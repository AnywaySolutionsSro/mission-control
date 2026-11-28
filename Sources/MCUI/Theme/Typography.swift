import SwiftUI

/// A tight type scale: SF Pro for UI, SF Mono for commands, paths and ids.
public enum Typography {
    public static let display = Font.system(size: 28, weight: .bold)
    public static let title = Font.system(size: 15, weight: .semibold)
    public static let headline = Font.system(size: 18, weight: .semibold)
    public static let body = Font.system(size: 13)
    public static let bodyEmphasis = Font.system(size: 13, weight: .semibold)
    public static let secondary = Font.system(size: 12.5)
    public static let small = Font.system(size: 11.5)
    public static let button = Font.system(size: 13, weight: .semibold)
    public static let section = Font.system(size: 10.5, weight: .semibold)
    public static let chip = Font.system(size: 10.5, weight: .bold).monospacedDigit()
    public static let keycap = Font.system(size: 9.5, weight: .semibold, design: .rounded)
    public static let mono = Font.system(size: 13, design: .monospaced)
    public static let monoSmall = Font.system(size: 11.5, design: .monospaced)
    public static let numeric = Font.system(size: 11.5, weight: .medium).monospacedDigit()
    /// Counts on the sidebar rail's icons and the project initials.
    public static let railBadge = Font.system(size: 9.5, weight: .bold).monospacedDigit()

    /// Letter spacing for uppercase section labels.
    public static let sectionTracking: CGFloat = 1.4
    /// Letter spacing for the uppercase chip labels.
    public static let chipTracking: CGFloat = 0.8
}

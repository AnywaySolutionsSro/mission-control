import AppKit
import SwiftUI

/// Colour tokens for direction A, "flight deck". Each token resolves per appearance.
///
/// Amber (`signal`) is reserved for "waiting on you": the inbox badge, the WAITING
/// chip, the selected card's rim and glow, and waiting sessions. Nothing else uses it.
public enum Palette {
    // Base
    public static let canvas = dynamic(light: 0xF2F3F5, dark: 0x0B0C0F)
    public static let canvasTop = dynamic(light: 0xFBF7F0, dark: 0x16130E)
    public static let surface = dynamic(light: 0xFFFFFF, dark: 0x14161B)
    public static let surfaceHover = dynamic(light: 0xF7F8FA, dark: 0x191B21)
    public static let well = dynamic(light: 0xF1F2F5, dark: 0x08090B)
    public static let stroke = dynamic(light: 0x000000, lightAlpha: 0.08, dark: 0xFFFFFF, darkAlpha: 0.07)
    public static let strokeStrong = dynamic(light: 0x000000, lightAlpha: 0.14, dark: 0xFFFFFF, darkAlpha: 0.14)

    // Text
    public static let textPrimary = dynamic(light: 0x111318, dark: 0xF1F2F4)
    public static let textSecondary = dynamic(light: 0x5A606B, dark: 0x9BA1AC)
    public static let textTertiary = dynamic(light: 0x8C919A, dark: 0x5E646E)

    // Signal: waiting on you
    public static let signal = dynamic(light: 0xD98300, dark: 0xFFB224)
    public static let signalSoft = dynamic(light: 0xD98300, lightAlpha: 0.12, dark: 0xFFB224, darkAlpha: 0.13)
    public static let signalGlow = dynamic(light: 0xF5A623, lightAlpha: 0.22, dark: 0xFFB224, darkAlpha: 0.22)

    // Quiet states
    public static let danger = dynamic(light: 0xC2463E, dark: 0xE8736B)
    public static let dangerSoft = dynamic(light: 0xC2463E, lightAlpha: 0.10, dark: 0xE8736B, darkAlpha: 0.13)
    public static let positive = dynamic(light: 0x1F9D55, dark: 0x3DDC84)
    public static let neutralSoft = dynamic(light: 0x000000, lightAlpha: 0.05, dark: 0xFFFFFF, darkAlpha: 0.07)

    // The live terminal's surface (matches `TerminalTheme`).
    public static let terminal = dynamic(light: 0xFBFBFC, dark: 0x08090B)

    // Primary action: a light pill on dark, a dark pill on light.
    public static let primaryFill = dynamic(light: 0x15171C, dark: 0xF1F2F4)
    public static let primaryText = dynamic(light: 0xFFFFFF, dark: 0x0B0C0F)

    static func dynamic(light: UInt32, lightAlpha: CGFloat = 1, dark: UInt32, darkAlpha: CGFloat = 1) -> Color {
        let lightColor = nsColor(light, alpha: lightAlpha)
        let darkColor = nsColor(dark, alpha: darkAlpha)
        return Color(nsColor: NSColor(name: nil) { appearance in
            isDark(appearance) ? darkColor : lightColor
        })
    }

    static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    static func nsColor(_ hex: UInt32, alpha: CGFloat) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}

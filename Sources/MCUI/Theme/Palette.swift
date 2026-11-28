import AppKit
import SwiftUI

/// Colour tokens: black and grey neutrals, blue as the one accent, and a semantic family.
///
/// Neutrals are true greys (equal or near-equal R, G, B) in both appearances, so the
/// canvas stays calm and colour only ever means something. Colour carries meaning, with
/// the same logic in both appearances (deeper hues on light, brighter hues on dark;
/// soft = the solid at low alpha):
/// - `accent` blue: primary actions, selection, focus, links, "working", info, the brand.
/// - `warning` amber (graphics: `signal`): waiting on you.
/// - `danger` red: errors, deny, failed sessions, offline.
/// - `success` green: approve, allowed, connected, done.
/// - `violet` and `teal`: identity only (the Claude and Codex badges), never state.
public enum Palette {
    // Base
    public static let canvas = dynamic(light: 0xF2F2F4, dark: 0x0B0C0E)
    public static let canvasTop = dynamic(light: 0xF8F8F9, dark: 0x141517)
    public static let surface = dynamic(light: 0xFFFFFF, dark: 0x151619)
    public static let surfaceHover = dynamic(light: 0xF7F7F8, dark: 0x1B1C20)
    public static let well = dynamic(light: 0xF0F0F2, dark: 0x08090A)
    public static let stroke = dynamic(light: 0x000000, lightAlpha: 0.08, dark: 0xFFFFFF, darkAlpha: 0.07)
    public static let strokeStrong = dynamic(light: 0x000000, lightAlpha: 0.14, dark: 0xFFFFFF, darkAlpha: 0.14)

    // Text (each passes WCAG AA, 4.5:1, on canvas, surface, hover and well).
    public static let textPrimary = dynamic(light: 0x121316, dark: 0xF1F2F4)
    public static let textSecondary = dynamic(light: 0x5B5F67, dark: 0x9DA1A8)
    public static let textTertiary = dynamic(light: 0x676B73, dark: 0x83878F)

    // Accent: primary actions, selection, focus, links, working, info, the brand mark.
    public static let accent = dynamic(light: 0x1F5AD8, dark: 0x6AA6FF)
    public static let accentSoft = dynamic(light: 0x1F5AD8, lightAlpha: 0.11, dark: 0x6AA6FF, darkAlpha: 0.15)

    // Warning: waiting on you. `warning` is the text-safe amber (text, the inbox badge);
    // `signal` is the vivid amber for graphics (dots, rims, accent bars).
    public static let warning = dynamic(light: 0x9E5A00, dark: 0xFFB547)
    public static let warningSoft = dynamic(light: 0xE08A00, lightAlpha: 0.14, dark: 0xFFB547, darkAlpha: 0.15)
    public static let warningGlow = dynamic(light: 0xF5A623, lightAlpha: 0.24, dark: 0xFFB547, darkAlpha: 0.22)
    public static let signal = dynamic(light: 0xE08A00, dark: 0xFFB547)
    public static let signalSoft = warningSoft
    public static let signalGlow = warningGlow

    // Danger: errors, deny, failed.
    public static let danger = dynamic(light: 0xBF2F3E, dark: 0xFF7480)
    public static let dangerSoft = dynamic(light: 0xBF2F3E, lightAlpha: 0.11, dark: 0xFF7480, darkAlpha: 0.15)

    // Success: approve, allowed, connected, done.
    public static let success = dynamic(light: 0x0E7842, dark: 0x45D88F)
    public static let successSoft = dynamic(light: 0x0E7842, lightAlpha: 0.11, dark: 0x45D88F, darkAlpha: 0.14)

    // Identity: which agent runs a session.
    public static let violet = dynamic(light: 0x6A4FE0, dark: 0xB3A4FF)
    public static let violetSoft = dynamic(light: 0x6A4FE0, lightAlpha: 0.11, dark: 0xB3A4FF, darkAlpha: 0.15)
    public static let teal = dynamic(light: 0x08737C, dark: 0x4FD3DB)
    public static let tealSoft = dynamic(light: 0x08737C, lightAlpha: 0.11, dark: 0x4FD3DB, darkAlpha: 0.14)

    public static let neutralSoft = dynamic(light: 0x000000, lightAlpha: 0.05, dark: 0xFFFFFF, darkAlpha: 0.07)

    // The live terminal's surface (matches `TerminalTheme`).
    public static let terminal = dynamic(light: terminalLight, dark: terminalDark)
    static let terminalLight: UInt32 = 0xFBFBFC
    static let terminalDark: UInt32 = 0x08090B

    // Filled actions: deep hue + white on light, bright hue + near-black on dark.
    public static let primaryFill = dynamic(light: 0x2563EB, dark: 0x6AA6FF)
    public static let approveFill = dynamic(light: 0x14874F, dark: 0x45D88F)
    public static let primaryText = dynamic(light: 0xFFFFFF, dark: 0x0B0C0E)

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

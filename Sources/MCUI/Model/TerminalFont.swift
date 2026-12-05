import AppKit
import SwiftUI

/// The live terminal's typeface: an installed fixed-pitch family and a point size.
/// Monaco 12 by default; SF Mono (the system monospaced font) whenever the family is missing.
public struct TerminalFont: Equatable, Sendable {
    public static let defaultFamily = "Monaco"
    public static let defaultSize: CGFloat = 12
    public static let sizes: ClosedRange<CGFloat> = 9...24
    /// Longer names are not font family names; they read as unset.
    static let maxFamilyLength = 128
    public static let standard = TerminalFont(family: defaultFamily, size: defaultSize)

    public let family: String
    public let size: CGFloat

    /// The size is rounded and clamped to `sizes`; an empty, overlong or control-character
    /// family becomes the default.
    public init(family: String, size: CGFloat) {
        let trimmed = family.trimmingCharacters(in: .whitespacesAndNewlines)
        self.family = Self.isPlausibleFamily(trimmed) ? trimmed : Self.defaultFamily
        self.size = Self.clamp(size)
    }

    static func clamp(_ size: CGFloat) -> CGFloat {
        guard size.isFinite else { return defaultSize }
        return min(max(size.rounded(), sizes.lowerBound), sizes.upperBound)
    }

    static func isPlausibleFamily(_ family: String) -> Bool {
        !family.isEmpty && family.count <= maxFamilyLength
            && !family.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    /// The font to draw with: the family's regular face, or SF Mono when it is not installed.
    @MainActor
    public func resolve(lookup: @MainActor (String, CGFloat) -> NSFont? = TerminalFont.installedFont) -> NSFont {
        lookup(family, size) ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// The installed family's regular face, or nil.
    @MainActor
    public static func installedFont(family: String, size: CGFloat) -> NSFont? {
        NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size)
    }

    /// Installed fixed-pitch families by name, without the system's hidden (".") ones.
    @MainActor
    public static func installedFamilies() -> [String] {
        families(fromFontNames: NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask))
    }

    /// The sorted, unique families of `names` (PostScript names); none when there are none.
    @MainActor
    static func families(fromFontNames names: [String]?) -> [String] {
        let families = (names ?? []).compactMap { NSFont(name: $0, size: defaultSize)?.familyName }
        return Set(families.filter { !$0.hasPrefix(".") })
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

extension EnvironmentValues {
    /// The live terminal's font, from Settings.
    @Entry public var terminalFont: TerminalFont = .standard
}

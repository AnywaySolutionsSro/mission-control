/// Classifies scalars for `TextSanitizer`: hidden (control, format, private-use,
/// unassigned, line/paragraph separator, every default-ignorable code point such as
/// U+034F, U+17B4, U+180B and the Hangul fillers, tags, variation selectors, and
/// combining marks beyond two per base character), whitespace, or visible.
struct ScalarFilter {
    enum Kind: Equatable {
        case visible
        case whitespace
        case hidden
    }

    static let maxMarksPerBase = 2

    private static let invisibleCategories: Set<Unicode.GeneralCategory> = [
        .control, .format, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator,
    ]
    private static let invisibleRanges: [ClosedRange<UInt32>] = [
        0x115F...0x1160,    // Hangul choseong/jungseong fillers
        0x3164...0x3164,    // Hangul filler
        0xFE00...0xFE0F,    // variation selectors
        0xFFA0...0xFFA0,    // halfwidth Hangul filler
        0xE0000...0xE007F,  // tags
        0xE0100...0xE01EF,  // variation selectors supplement
    ]
    private static let markCategories: Set<Unicode.GeneralCategory> = [.nonspacingMark, .enclosingMark]

    private var marksSinceBase = 0

    /// True for scalars that are never shown as-is: whitespace controls included.
    static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        invisibleCategories.contains(scalar.properties.generalCategory)
            || scalar.properties.isDefaultIgnorableCodePoint
            || invisibleRanges.contains { $0.contains(scalar.value) }
    }

    /// Classifies `scalar`. Only visible base characters and whitespace reset the
    /// combining-mark count; hidden scalars do not.
    mutating func classify(_ scalar: Unicode.Scalar) -> Kind {
        if scalar.properties.isWhitespace {
            marksSinceBase = 0
            return .whitespace
        }
        if Self.isInvisible(scalar) {
            return .hidden
        }
        guard Self.markCategories.contains(scalar.properties.generalCategory) else {
            marksSinceBase = 0
            return .visible
        }
        guard marksSinceBase < Self.maxMarksPerBase else { return .hidden }
        marksSinceBase += 1
        return .visible
    }
}

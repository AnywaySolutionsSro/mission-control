/// Classifies scalars for `TextSanitizer`: hidden (control, format, private-use,
/// unassigned, line/paragraph separator, every default-ignorable code point such as
/// U+034F, U+17B4, U+180B and the Hangul fillers, tags, variation selectors), whitespace,
/// visible, or excess: a nonspacing or enclosing mark beyond four per base, a spacing mark
/// beyond three per base, a virama beyond five per stack, or a regional indicator beyond
/// sixteen in a row. The layout check (`CardTextLayout`) decides the rest.
struct ScalarFilter {
    enum Kind: Equatable {
        case visible
        case whitespace
        case hidden
        /// Visible, but past a per-base limit: dropped like a hidden scalar, and reported
        /// as a change (`SanitizedText.capped`).
        case excess
    }

    static let maxMarksPerBase = 4
    /// Spacing combining marks (Mc) one base keeps.
    static let maxSpacingMarksPerBase = 3
    /// Viramas one stack keeps: a longer stack draws as an unbreakable or overprinted run.
    static let maxViramasPerStack = 5
    /// Regional indicators in a row: a long run is costly to lay out (seconds for a thousand).
    static let maxRegionalIndicatorRun = 16
    private static let regionalIndicators: ClosedRange<UInt32> = 0x1F1E6...0x1F1FF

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
    private var spacingMarksSinceBase = 0
    /// Viramas (canonical combining class 9) in the current stack: a base right after a
    /// virama joins the stack instead of starting a new one.
    private var viramasInStack = 0
    private var afterVirama = false
    private var regionalIndicatorRun = 0

    /// True for scalars that are never shown as-is: whitespace controls included.
    static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        invisibleCategories.contains(scalar.properties.generalCategory)
            || scalar.properties.isDefaultIgnorableCodePoint
            || invisibleRanges.contains { $0.contains(scalar.value) }
    }

    /// Classifies `scalar`. Only visible base characters and whitespace reset the mark
    /// counts; hidden scalars do not. A scalar past a per-base limit is `.excess`.
    mutating func classify(_ scalar: Unicode.Scalar) -> Kind {
        if scalar.properties.isWhitespace {
            reset(continuingStack: false)
            regionalIndicatorRun = 0
            return .whitespace
        }
        if Self.isInvisible(scalar) {
            return .hidden
        }
        guard !Self.regionalIndicators.contains(scalar.value) else {
            reset(continuingStack: false)
            regionalIndicatorRun += 1
            return regionalIndicatorRun > Self.maxRegionalIndicatorRun ? .excess : .visible
        }
        regionalIndicatorRun = 0
        if scalar.properties.canonicalCombiningClass == .virama {
            return virama()
        }
        let category = scalar.properties.generalCategory
        if Self.markCategories.contains(category) {
            guard marksSinceBase < Self.maxMarksPerBase else { return .excess }
            marksSinceBase += 1
            afterVirama = false
            return .visible
        }
        if category == .spacingMark {
            guard spacingMarksSinceBase < Self.maxSpacingMarksPerBase else { return .excess }
            spacingMarksSinceBase += 1
            afterVirama = false
            return .visible
        }
        reset(continuingStack: afterVirama)
        return .visible
    }

    /// A dropped virama still joins the next base to the stack, so a long stack stays one
    /// stack and keeps only its first viramas.
    private mutating func virama() -> Kind {
        afterVirama = true
        guard viramasInStack < Self.maxViramasPerStack else { return .excess }
        viramasInStack += 1
        return .visible
    }

    private mutating func reset(continuingStack: Bool) {
        marksSinceBase = 0
        spacingMarksSinceBase = 0
        viramasInStack = continuingStack ? viramasInStack : 0
        afterVirama = false
    }
}

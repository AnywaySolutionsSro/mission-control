import CoreGraphics

/// A table's column widths: proportional to their content, between a minimum and a maximum.
///
/// Worked out from the widths measured when the table was parsed (`MarkdownTable.ColumnMeasure`,
/// in character units), so no text is measured for it. Each column has a natural width (its
/// longest cell on one line, capped at `Bounds.maximum`) and a minimum (its longest word,
/// between `Bounds.minimum` and the natural width).
/// - With room for every natural width, the columns take them.
/// - With room for the minimums only, each column gets its minimum plus a share of the rest
///   in proportion to how much more it wants.
/// - With less room, the columns take their minimums, and the table scrolls sideways.
struct TableColumnLayout: Hashable, Sendable {
    struct Bounds: Hashable, Sendable {
        let minimum: CGFloat
        let maximum: CGFloat
    }

    /// The conversation's tables.
    static let inline = Bounds(minimum: 56, maximum: 320)
    /// The full table view's, before the user resizes a column.
    static let full = Bounds(minimum: 64, maximum: 480)
    /// Points per character unit at the tables' font, with a little slack.
    static let unit: CGFloat = 7
    /// A cell's horizontal padding, both sides.
    static let padding: CGFloat = 2 * 8

    let natural: [CGFloat]
    let minimum: [CGFloat]

    init(measures: [MarkdownTable.ColumnMeasure], bounds: Bounds) {
        natural = measures.map { measure in
            Self.clamp(CGFloat(measure.natural) * Self.unit + Self.padding, bounds.minimum, bounds.maximum)
        }
        minimum = zip(measures, natural).map { measure, natural in
            Self.clamp(CGFloat(measure.word) * Self.unit + Self.padding, bounds.minimum, natural)
        }
    }

    var naturalWidth: CGFloat { natural.reduce(0, +) }
    var minimumWidth: CGFloat { minimum.reduce(0, +) }

    /// The widths in `available` points; nil (no limit) gives the natural widths.
    func widths(in available: CGFloat?) -> [CGFloat] {
        guard let available, available < naturalWidth else { return natural }
        guard available > minimumWidth else { return minimum }
        let share = (available - minimumWidth) / (naturalWidth - minimumWidth)
        return zip(minimum, natural).map { low, high in (low + (high - low) * share).rounded(.down) }
    }

    static func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
        min(max(value, low), high).rounded(.up)
    }
}

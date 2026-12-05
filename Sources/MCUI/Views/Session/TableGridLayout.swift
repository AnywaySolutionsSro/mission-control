import SwiftUI

/// Lays a table's cells out as a grid: subviews in row order, `columns` to a row. Column
/// widths come from `TableColumnLayout` (no text is measured for them); each row is as tall
/// as its tallest cell at those widths, and every cell is given the row's height.
///
/// Measured once per width offered: the cache keeps the widths and row heights for the last
/// widths asked, so another layout pass at the same width (a scroll, a redraw) measures
/// nothing. A change of cells starts a new cache.
///
/// `scrolls`: the table sits in a sideways scroll view and takes its natural widths. Else it
/// fits the width offered, and with no width offered (`ViewThatFits` asking its ideal size)
/// it answers with its minimum widths, so a table that cannot fit is drawn scrolling instead.
struct TableGridLayout: Layout {
    let columns: Int
    let widths: TableColumnLayout
    let scrolls: Bool

    struct Measured {
        let widths: [CGFloat]
        let heights: [CGFloat]

        var size: CGSize { CGSize(width: widths.reduce(0, +), height: heights.reduce(0, +)) }
    }

    struct Cache {
        var measured: [CGFloat?: Measured] = [:]
    }

    /// The most widths a cache remembers.
    static let cacheLimit = 4

    func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        measure(proposal.width, subviews: subviews, cache: &cache).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let measured = measure(proposal.width, subviews: subviews, cache: &cache)
        var y = bounds.minY
        for (row, height) in measured.heights.enumerated() {
            var x = bounds.minX
            for (column, width) in measured.widths.enumerated() {
                let index = row * columns + column
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: width, height: height))
                x += width
            }
            y += height
        }
    }

    /// The widths for `width` offered: natural when scrolling, minimum with none offered.
    func columnWidths(for width: CGFloat?) -> [CGFloat] {
        if scrolls { return widths.natural }
        guard let width else { return widths.minimum }
        return widths.widths(in: width)
    }

    func measure(_ width: CGFloat?, subviews: Subviews, cache: inout Cache) -> Measured {
        if let measured = cache.measured[width] { return measured }
        let columnWidths = columnWidths(for: width)
        let rows = columns > 0 ? subviews.count / columns : 0
        let heights = (0..<rows).map { row in
            columnWidths.indices.reduce(CGFloat(0)) { tallest, column in
                let size = subviews[row * columns + column].sizeThatFits(ProposedViewSize(width: columnWidths[column], height: nil))
                return max(tallest, size.height.rounded(.up))
            }
        }
        let measured = Measured(widths: columnWidths, heights: heights)
        if cache.measured.count >= Self.cacheLimit { cache.measured = [:] }
        cache.measured[width] = measured
        return measured
    }
}

import Foundation

/// A GFM pipe table, parsed: its header, each column's alignment, and its rows, every row
/// exactly as wide as the header. Cells carry their inline Markdown rendered and made inert
/// (`MarkdownInline`, then `MarkdownBlock.inert`: a link reads as its text and its URL, and
/// nothing opens), their plain text (for sorting, filtering and copying), and their source
/// (for copying as Markdown).
///
/// Bounded: `MarkdownRenderer.Limits.tableColumns` columns, `tableRows` rows and `tableCell`
/// characters of source per cell. What is cut is counted (`droppedRows`, `droppedColumns`).
/// Each column's width in character units is measured once, when the table is parsed, so the
/// views never measure text to lay the table out (`TableColumnLayout`).
public struct MarkdownTable: Hashable, Sendable {
    /// The rows the conversation shows; the full table view shows them all.
    public static let inlineRows = 20

    public enum Alignment: Hashable, Sendable {
        /// `---`: no colon, drawn leading.
        case none
        /// `:---`
        case leading
        /// `:---:`
        case center
        /// `---:`
        case trailing
    }

    public struct Cell: Hashable, Sendable {
        /// The rendered, inert inline text.
        public let text: AttributedString
        /// `text`'s characters.
        public let plain: String
        /// The cell's Markdown, with every pipe in it escaped (`\|`).
        public let source: String

        public static let empty = Cell(text: AttributedString(), plain: "", source: "")
    }

    /// How wide a column's text is, in character units (an East Asian wide character counts
    /// two): its longest cell on one line, and its longest word.
    public struct ColumnMeasure: Hashable, Sendable {
        public let natural: Int
        public let word: Int
    }

    public let header: [Cell]
    public let alignments: [Alignment]
    public let rows: [[Cell]]
    /// Rows past `Limits.tableRows`, not kept.
    public let droppedRows: Int
    /// Columns past `Limits.tableColumns`, not kept.
    public let droppedColumns: Int
    /// The header and the first `inlineRows` rows, measured.
    public let inlineMeasures: [ColumnMeasure]
    /// The header and every row, measured.
    public let fullMeasures: [ColumnMeasure]

    public var columnCount: Int { header.count }
    /// The rows the source had, kept or not.
    public var totalRows: Int { rows.count + droppedRows }
    /// The rows the conversation shows.
    public var inlineRowCount: Int { min(rows.count, Self.inlineRows) }

    init(header: [Cell], alignments: [Alignment], rows: [[Cell]], droppedRows: Int, droppedColumns: Int) {
        self.header = header
        self.alignments = alignments
        self.rows = rows
        self.droppedRows = droppedRows
        self.droppedColumns = droppedColumns
        inlineMeasures = Self.measure(header: header, rows: rows.prefix(Self.inlineRows))
        fullMeasures = rows.count <= Self.inlineRows ? inlineMeasures : Self.measure(header: header, rows: rows[...])
    }

    /// The same table with `transform` applied to every cell's text (plain text and source
    /// stay).
    func mapText(_ transform: (AttributedString) -> AttributedString) -> MarkdownTable {
        func map(_ cell: Cell) -> Cell { Cell(text: transform(cell.text), plain: cell.plain, source: cell.source) }
        return MarkdownTable(
            header: header.map(map), alignments: alignments, rows: rows.map { $0.map(map) }, droppedRows: droppedRows,
            droppedColumns: droppedColumns)
    }

    // MARK: Measuring

    static func measure(header: [Cell], rows: ArraySlice<[Cell]>) -> [ColumnMeasure] {
        header.indices.map { column in
            var natural = units(header[column].plain)
            var word = longestWord(header[column].plain)
            for row in rows {
                natural = max(natural, units(row[column].plain))
                word = max(word, longestWord(row[column].plain))
            }
            return ColumnMeasure(natural: natural, word: word)
        }
    }

    static func longestWord(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).reduce(0) { max($0, units($1)) }
    }

    /// `text`'s width in character units: two for an East Asian wide character or an emoji.
    static func units(_ text: some StringProtocol) -> Int {
        text.reduce(0) { $0 + (isWide($1) ? 2 : 1) }
    }

    static func isWide(_ character: Character) -> Bool {
        guard let value = character.unicodeScalars.first?.value else { return false }
        return wideRanges.contains { $0.contains(value) }
    }

    private static let wideRanges: [ClosedRange<UInt32>] = [
        0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60,
        0xFFE0...0xFFE6, 0x1F300...0x1FAFF, 0x20000...0x3FFFD,
    ]
}

/// Builds one `MarkdownTable` from its lines: the header, the delimiter row, then a row per
/// line. Missing cells are empty, extra cells are dropped (GFM).
struct MarkdownTableBuilder {
    private let header: [MarkdownTable.Cell]
    private let alignments: [MarkdownTable.Alignment]
    private let columns: Int
    private var rows: [[MarkdownTable.Cell]] = []
    private var droppedRows = 0
    private let droppedColumns: Int

    /// `header` and `delimiter` must be a table's first lines (`MarkdownTableRow.startsTable`).
    init(header: Substring, delimiter: Substring) {
        let cells = MarkdownTableRow.cells(header)
        columns = min(cells.count, MarkdownRenderer.Limits.tableColumns)
        droppedColumns = cells.count - columns
        self.header = cells.prefix(columns).map(Self.cell)
        alignments = MarkdownTableRow.cells(delimiter).prefix(columns).map(MarkdownTableRow.alignment)
    }

    mutating func add(_ line: Substring) {
        guard rows.count < MarkdownRenderer.Limits.tableRows else {
            droppedRows += 1
            return
        }
        let cells = MarkdownTableRow.cells(line)
        rows.append((0..<columns).map { $0 < cells.count ? Self.cell(cells[$0]) : .empty })
    }

    func finish() -> MarkdownTable {
        MarkdownTable(header: header, alignments: alignments, rows: rows, droppedRows: droppedRows, droppedColumns: droppedColumns)
    }

    /// A cell from its source: bounded, its escaped pipes made plain, rendered and made inert.
    static func cell(_ raw: String) -> MarkdownTable.Cell {
        let source = MarkdownInline.bound(raw, to: MarkdownRenderer.Limits.tableCell)
        let text = MarkdownBlock.inert(MarkdownInline.renderCell(MarkdownTableRow.unescaped(source)))
        return MarkdownTable.Cell(text: text, plain: String(text.characters), source: MarkdownTableRow.escaped(source))
    }
}

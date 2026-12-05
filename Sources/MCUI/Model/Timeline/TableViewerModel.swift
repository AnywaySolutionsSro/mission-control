import CoreGraphics
import Foundation
import Observation

/// One cell of the full table view, by its place on screen: the row's position among the
/// rows shown (after filter and sort) and the column.
public struct TableCellPosition: Hashable, Sendable {
    public let row: Int
    public let column: Int

    public init(row: Int, column: Int) {
        self.row = row
        self.column = column
    }
}

/// The full table view's state: the rows shown (filtered, then sorted), the selected cells,
/// the column widths, and what its keys do. Every key is a row of `ShortcutCatalog.tableView`.
///
/// The selection is a rectangle between an anchor and the cursor; arrows move the cursor
/// (and the anchor with it), ⇧ arrows move the cursor alone. A change of filter or sort
/// clears it.
@MainActor
@Observable
public final class TableViewerModel: Identifiable {
    public nonisolated let id = UUID()
    public let table: MarkdownTable
    /// Rows shown, as indices into `table.rows`.
    public private(set) var order: [Int]
    public private(set) var filter = ""
    public private(set) var sort: TableSort?
    public private(set) var cursor: TableCellPosition?
    public private(set) var anchor: TableCellPosition?
    /// Each column's width; the user drags a header's edge to change one.
    public private(set) var widths: [CGFloat]
    /// Moves when ⌘F asks the filter field for the keyboard.
    public private(set) var filterRequests = 0
    /// The format of the last copy, for the toolbar's "Copied".
    public private(set) var copied: TableExport.Format?
    /// The narrowest a column is dragged to.
    public static let minimumWidth: CGFloat = 40
    public static let maximumWidth: CGFloat = 2_000
    /// Room in a header for its sort arrow.
    public static let sortRoom: CGFloat = 14

    let pasteboard: PasteboardWriter
    let close: @MainActor () -> Void

    public init(table: MarkdownTable, pasteboard: PasteboardWriter = .general, close: @escaping @MainActor () -> Void) {
        self.table = table
        self.pasteboard = pasteboard
        self.close = close
        order = Array(table.rows.indices)
        widths = TableColumnLayout(measures: table.fullMeasures, bounds: TableColumnLayout.full).natural.map { $0 + Self.sortRoom }
    }

    // MARK: Filter and sort

    public func setFilter(_ text: String) {
        filter = text
        reorder()
    }

    /// A click on `column`'s header: ascending, descending, off.
    public func toggleSort(_ column: Int) {
        sort = TableSort.next(after: sort, column: column)
        reorder()
    }

    private func reorder() {
        let needle = filter.trimmingCharacters(in: .whitespaces)
        var rows = Array(table.rows.indices)
        if !needle.isEmpty {
            rows = rows.filter { row in
                table.rows[row].contains { $0.plain.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
            }
        }
        order = sort?.ordered(rows, in: table) ?? rows
        cursor = nil
        anchor = nil
    }

    // MARK: Selection

    /// A click on a cell; with ⇧ the selection grows to it.
    public func select(_ cell: TableCellPosition, extending: Bool) {
        cursor = cell
        if !extending || anchor == nil { anchor = cell }
    }

    /// The selected rectangle: rows (positions in `order`) and columns; nil with nothing selected.
    public var selection: (rows: ClosedRange<Int>, columns: ClosedRange<Int>)? {
        guard let cursor, let anchor else { return nil }
        return (min(cursor.row, anchor.row)...max(cursor.row, anchor.row),
                min(cursor.column, anchor.column)...max(cursor.column, anchor.column))
    }

    public func isSelected(_ cell: TableCellPosition) -> Bool {
        guard let selection else { return false }
        return selection.rows.contains(cell.row) && selection.columns.contains(cell.column)
    }

    func selectAll() {
        guard !order.isEmpty else { return }
        anchor = TableCellPosition(row: 0, column: 0)
        cursor = TableCellPosition(row: order.count - 1, column: table.columnCount - 1)
    }

    /// Moves the cursor by `rows` and `columns`, within the table; the first move selects the
    /// first cell.
    func move(rows: Int, columns: Int, extending: Bool) {
        guard !order.isEmpty else { return }
        guard let cursor else {
            select(TableCellPosition(row: 0, column: 0), extending: false)
            return
        }
        let next = TableCellPosition(
            row: min(max(cursor.row + rows, 0), order.count - 1),
            column: min(max(cursor.column + columns, 0), table.columnCount - 1))
        select(next, extending: extending)
    }

    // MARK: Keys

    /// Handles a key of the table view; false when it is not one.
    public func handle(_ input: KeyInput) -> Bool {
        guard let intent = AssistantKeys.intent(for: input, in: .tableViewer) else { return false }
        perform(intent)
        return true
    }

    func perform(_ intent: KeyIntent) {
        switch intent {
        case .movePrevious: move(rows: -1, columns: 0, extending: false)
        case .moveNext: move(rows: 1, columns: 0, extending: false)
        case .moveLeft: move(rows: 0, columns: -1, extending: false)
        case .moveRight: move(rows: 0, columns: 1, extending: false)
        case .extendUp: move(rows: -1, columns: 0, extending: true)
        case .extendDown: move(rows: 1, columns: 0, extending: true)
        case .extendLeft: move(rows: 0, columns: -1, extending: true)
        case .extendRight: move(rows: 0, columns: 1, extending: true)
        case .selectAllCells: selectAll()
        case .copySelection: copy(.tsv, everything: false)
        case .focusSearch: filterRequests += 1
        case .sortColumn: toggleSort(cursor?.column ?? sort?.column ?? 0)
        case .cancel: close()
        default: break
        }
    }

    // MARK: Columns

    /// Sets `column`'s width, between `minimumWidth` and `maximumWidth`.
    public func resize(_ column: Int, to width: CGFloat) {
        guard widths.indices.contains(column), width.isFinite else { return }
        widths[column] = min(max(width, Self.minimumWidth), Self.maximumWidth).rounded()
    }

    // MARK: Copy

    /// The text a copy would write: the selection (with nothing selected, everything), or
    /// every row shown with the header.
    public func text(_ format: TableExport.Format, everything: Bool) -> String {
        guard !everything, let selection else {
            return TableExport.text(table, rows: order, columns: Array(table.header.indices), format: format, header: true)
        }
        let rows = selection.rows.map { order[$0] }
        return TableExport.text(table, rows: rows, columns: Array(selection.columns), format: format, header: false)
    }

    /// Writes `text(format, everything:)` to the pasteboard.
    public func copy(_ format: TableExport.Format, everything: Bool) {
        pasteboard.write(text(format, everything: everything))
        copied = format
    }

    /// What ⌘C from the Edit menu writes.
    public func copySelectionProviders() -> [NSItemProvider] {
        let text = text(.tsv, everything: false)
        copied = .tsv
        return [NSItemProvider(object: text as NSString)]
    }

    /// "12 rows" or "3 of 12 rows".
    public var rowSummary: String {
        let total = table.rows.count
        let noun = total == 1 ? "row" : "rows"
        return order.count == total ? "\(total) \(noun)" : "\(order.count) of \(total) \(noun)"
    }
}

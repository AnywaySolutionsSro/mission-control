import AppKit
import SwiftUI
import Testing
@testable import MCUI

enum TableSamples {
    static let narrow = """
    | Route | CLS | Status |
    |:--|--:|:-:|
    | /pricing | 0.04 | **fixed** |
    | /blog | 0.31 | `open` |
    | /about | 0.00 | fine, nothing moved on this page during the whole scan |
    """

    static var wide: String {
        let columns = (1...10).map { "Column \($0)" }
        let header = "| " + columns.joined(separator: " | ") + " |"
        let rule = "|" + String(repeating: " --- |", count: 10)
        let rows = (1...3).map { row in "| " + (1...10).map { "value \(row).\($0) with words" }.joined(separator: " | ") + " |" }
        return ([header, rule] + rows).joined(separator: "\n")
    }

    static var long: String {
        let rows = (1...45).map { "| \($0) | item \($0) | \($0 * 37 % 101) |" }
        return (["| # | Name | Score |", "|--:|---|--:|"] + rows).joined(separator: "\n")
    }

    static func table(_ source: String) -> MarkdownTable {
        MD.table(MD.render(source).first)!
    }
}

@MainActor
struct MarkdownTableSnapshotTests {
    let opener = TableOpener { _ in }
    let pasteboard = PasteboardWriter { _ in }

    func inline(_ source: String, width: CGFloat, height: CGFloat, named name: String, testName: String = #function) {
        assertAppearances(
            of: Canvas(alignment: .topLeading) {
                MarkdownTableView(table: TableSamples.table(source), pasteboard: pasteboard)
                    .environment(\.tableOpener, opener)
                    .frame(width: width)
            },
            size: CGSize(width: width + 48, height: height),
            named: name, testName: testName)
    }

    @Test func narrowTable() {
        inline(TableSamples.narrow, width: 420, height: 260, named: "table-narrow")
    }

    @Test func wideTable() {
        inline(TableSamples.wide, width: 520, height: 230, named: "table-wide")
    }

    @Test func longTable() {
        inline(TableSamples.long, width: 420, height: 720, named: "table-long")
    }

    @Test func fullView() {
        let model = TableViewerModel(table: TableSamples.table(TableSamples.long), pasteboard: pasteboard, close: {})
        model.toggleSort(2)
        model.select(TableCellPosition(row: 1, column: 0), extending: false)
        model.select(TableCellPosition(row: 2, column: 1), extending: true)
        assertAppearances(of: TableViewerSheet(model: model), size: CGSize(width: 900, height: 600), named: "table-full")
    }

    @Test func fullViewFilteredAndCut() {
        var source = (["| a | b |", "|---|---|"] + (0..<(MarkdownRenderer.Limits.tableRows + 3)).map { "| r\($0) | x |" })
        source[2] = "| needle | **bold** |"
        let model = TableViewerModel(table: TableSamples.table(source.joined(separator: "\n")), pasteboard: pasteboard, close: {})
        model.setFilter("needle")
        model.copy(.csv, everything: true)
        assertAppearances(of: TableViewerSheet(model: model), size: CGSize(width: 760, height: 420), named: "table-full-filtered")
    }
}

@MainActor
struct MarkdownTableViewActionTests {
    final class Copies: @unchecked Sendable {
        var all: [String] = []
    }

    @Test func copyWritesMarkdownAndOpenAsksTheOpener() async {
        let copies = Copies()
        let opened = Opened()
        let table = TableSamples.table(TableSamples.narrow)
        let view = MarkdownTableView(table: table, pasteboard: PasteboardWriter { copies.all.append($0) }, copiedDuration: .zero)
        view.copy()
        await view.performCopy().value
        #expect(copies.all == [TableExport.markdown(table), TableExport.markdown(table)])
        view.open()
        MarkdownTableView.open(table, with: TableOpener { opened.all.append($0) })
        #expect(opened.all == [table])
        // Without an opener, "Show all" is muted and does nothing.
        let host = NSHostingView(rootView: MarkdownTableView(table: TableSamples.table(TableSamples.long)))
        host.frame = CGRect(x: 0, y: 0, width: 400, height: 900)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > 0)
        let copied = NSHostingView(rootView: MarkdownTableView(table: table, copied: true))
        copied.layoutSubtreeIfNeeded()
        #expect(copied.fittingSize.width > 0)
    }

    final class Opened {
        var all: [MarkdownTable] = []
    }

    @Test func labelsAndSummaries() {
        let long = TableSamples.table(TableSamples.long)
        #expect(MarkdownTableView.summary(long) == "45 rows × 3 columns")
        #expect(MarkdownTableView.showAllTitle(long) == "Show all 45 rows")
        #expect(MarkdownTableView.accessibilityLabel(long) == "Table, 45 rows × 3 columns")
        let one = TableSamples.table("| a |\n|---|\n| 1 |")
        #expect(MarkdownTableView.summary(one) == "1 row × 1 column")
        #expect(TableCellView.accessibilityLabel(long, row: -1, column: 1) == "Name")
        #expect(TableCellView.accessibilityLabel(long, row: 0, column: 1) == "Name: item 1")
        #expect(TableCellView.textAlignment(.center) == .center)
        #expect(TableCellView.textAlignment(.trailing) == .trailing)
        #expect(TableCellView.frameAlignment(.center) == .top)
        #expect(TableViewerHeaderCell.sortSymbol(nil, column: 0) == nil)
        #expect(TableViewerHeaderCell.sortSymbol(TableSort(column: 0, ascending: false), column: 0) == "chevron.down")
        #expect(TableViewerSheet.hints == "↑ move · ⇧↑ extend · ⌘A all · ⌘C copy · ⌘F filter · ↩ sort · esc close")
    }

    /// The grid measures each width once: laying the table out again at the same width (a
    /// scroll, a redraw) measures nothing, and a table too wide for its frame scrolls in it.
    @Test func theGridIsMeasuredOncePerWidth() {
        let probe = MeasureCount()
        let table = TableSamples.table(TableSamples.narrow)
        let layout = TableGridLayout(
            columns: table.columnCount,
            widths: TableColumnLayout(measures: table.inlineMeasures, bounds: TableColumnLayout.inline), scrolls: false)
        let host = NSHostingView(rootView: layout {
            ForEach(0..<(4 * table.columnCount), id: \.self) { _ in CountingCell(probe: probe) }
        }.frame(width: 300))
        host.frame = CGRect(x: 0, y: 0, width: 300, height: 400)
        host.layoutSubtreeIfNeeded()
        let first = probe.count
        #expect(first > 0)
        for offset in 1...5 {
            host.frame.origin.y = CGFloat(offset)
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
        }
        #expect(probe.count == first)
        // A cache holds a few widths; more start it again.
        let free = NSHostingView(rootView: layout {
            ForEach(0..<(4 * table.columnCount), id: \.self) { _ in CountingCell(probe: probe) }
        })
        for width in stride(from: 200, through: 600, by: 50) {
            free.frame = CGRect(x: 0, y: 0, width: CGFloat(width), height: 400)
            free.layoutSubtreeIfNeeded()
        }
        #expect(probe.count > first)
        #expect(layout.columnWidths(for: nil) == layout.widths.minimum)
        let scrolling = TableGridLayout(columns: 0, widths: layout.widths, scrolls: true)
        #expect(scrolling.columnWidths(for: 10) == layout.widths.natural)
        let empty = NSHostingView(rootView: scrolling { EmptyView() })
        empty.layoutSubtreeIfNeeded()
        #expect(empty.fittingSize.height == 0)
    }

    @Test func theReviewPaneDrawsATable() {
        let view = NSHostingView(rootView: ReviewMarkdownBlockView(block: .table(TableSamples.table(TableSamples.narrow))))
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 200)
        view.layoutSubtreeIfNeeded()
        #expect(view.fittingSize.height > 0)
    }

    @Test func theHostOpensAndClosesTheFullView() {
        let shown = TableViewPresence()
        var host = TableViewerHost(pasteboard: PasteboardWriter { _ in }, presence: { shown.states.append($0) })
        let table = TableSamples.table(TableSamples.narrow)
        let view = NSHostingView(rootView: Color.clear.modifier(host))
        view.layoutSubtreeIfNeeded()
        host.open(table)
        host.close()
        host.dismissed()
        // The model hears while the view is up, so the session's chords wait (I3).
        #expect(shown.states == [true, false, false])
        host = TableViewerHost()
        _ = NSHostingView(rootView: Color.clear.modifier(host))
    }
}

/// What a table view host told the model.
@MainActor
final class TableViewPresence {
    var states: [Bool] = []
}

/// Counts how often its cells are measured.
final class MeasureCount: @unchecked Sendable {
    var count = 0
}

struct CountingCell: View {
    let probe: MeasureCount

    var body: some View {
        CountingLayout(probe: probe) { Text("cell") }
    }
}

struct CountingLayout: Layout {
    let probe: MeasureCount

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        probe.count += 1
        return subviews.first?.sizeThatFits(proposal) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: proposal)
    }
}

/// The full table view's model: filter, sort, selection, keys, resizing and copies.
@MainActor
struct TableViewerModelTests {
    final class Copies: @unchecked Sendable {
        var all: [String] = []
    }

    let copies = Copies()

    final class Closes {
        var count = 0
    }

    func model(_ source: String = TableSamples.narrow, close: @escaping @MainActor () -> Void = {}) -> TableViewerModel {
        let copies = copies
        return TableViewerModel(table: TableSamples.table(source), pasteboard: PasteboardWriter { copies.all.append($0) }, close: close)
    }

    @Test func filterKeepsMatchingRowsAndClearsTheSelection() {
        let model = model()
        model.select(TableCellPosition(row: 0, column: 0), extending: false)
        model.setFilter("  OPEN ")
        #expect(model.order == [1])
        #expect(model.selection == nil)
        #expect(model.rowSummary == "1 of 3 rows")
        model.setFilter("")
        #expect(model.order == [0, 1, 2])
        #expect(model.rowSummary == "3 rows")
        model.setFilter("FÌXED")
        #expect(model.order == [0])
        model.setFilter("zzz")
        #expect(model.order.isEmpty)
        #expect(self.model("| a |\n|---|\n| 1 |").rowSummary == "1 row")
    }

    @Test func headerClicksSortAscendingDescendingOff() {
        let model = model()
        model.toggleSort(1)
        #expect(model.order == [2, 0, 1])
        model.toggleSort(1)
        #expect(model.order == [1, 0, 2])
        model.toggleSort(1)
        #expect(model.order == [0, 1, 2])
        #expect(model.sort == nil)
    }

    @Test func arrowsMoveShiftExtendsAndTheEdgesHold() {
        let model = model()
        #expect(model.handle(.down))
        #expect(model.cursor == TableCellPosition(row: 0, column: 0))
        #expect(model.handle(.right))
        #expect(model.handle(.down))
        #expect(model.handle(KeyInput(key: KeyEquivalent.downArrow.character, modifiers: .shift)))
        #expect(model.handle(KeyInput(key: KeyEquivalent.rightArrow.character, modifiers: .shift)))
        #expect(model.selection?.rows == 1...2)
        #expect(model.selection?.columns == 1...2)
        #expect(model.isSelected(TableCellPosition(row: 2, column: 2)))
        #expect(!model.isSelected(TableCellPosition(row: 0, column: 2)))
        for _ in 0..<5 { _ = model.handle(.down); _ = model.handle(.right) }
        #expect(model.cursor == TableCellPosition(row: 2, column: 2))
        for _ in 0..<5 { _ = model.handle(.up); _ = model.handle(.left) }
        #expect(model.cursor == TableCellPosition(row: 0, column: 0))
        #expect(model.handle(KeyInput(key: KeyEquivalent.upArrow.character, modifiers: .shift)))
        #expect(model.handle(KeyInput(key: KeyEquivalent.leftArrow.character, modifiers: .shift)))
        #expect(!model.handle(.character("x")))
    }

    @Test func commandKeysSelectAllCopyFilterSortAndClose() {
        let closes = Closes()
        let model = model { closes.count += 1 }
        #expect(model.handle(KeyInput(key: "a", modifiers: .command)))
        #expect(model.selection?.rows == 0...2 && model.selection?.columns == 0...2)
        #expect(model.handle(KeyInput(key: "c", modifiers: .command)))
        #expect(copies.all == ["/pricing\t0.04\tfixed\n/blog\t0.31\topen\n/about\t0.00\tfine, nothing moved on this page during the whole scan"])
        #expect(model.copied == .tsv)
        #expect(model.handle(KeyInput(key: "f", modifiers: .command)))
        #expect(model.filterRequests == 1)
        _ = model.handle(.right)
        #expect(model.handle(.return))
        #expect(model.sort == TableSort(column: 2, ascending: true))
        #expect(model.handle(.return))
        #expect(model.sort == TableSort(column: 2, ascending: false))
        #expect(model.handle(.escape))
        #expect(closes.count == 1)
    }

    @Test func anUnlistedKeyNeverClosesTheView() {
        let closes = Closes()
        let model = model { closes.count += 1 }
        model.perform(.confirm)
        model.perform(.interrupt)
        #expect(closes.count == 0)
        model.perform(.cancel)
        #expect(closes.count == 1)
    }

    @Test func anEmptyViewIgnoresMovesAndSelectAll() {
        let model = model()
        model.setFilter("nothing matches")
        _ = model.handle(.down)
        _ = model.handle(KeyInput(key: "a", modifiers: .command))
        #expect(model.cursor == nil)
        #expect(model.text(.tsv, everything: false) == "Route\tCLS\tStatus")
    }

    @Test func returnWithNothingSelectedSortsTheFirstColumn() {
        let model = model()
        #expect(model.handle(.return))
        #expect(model.sort == TableSort(column: 0, ascending: true))
    }

    @Test func copiesTheSelectionOrEverythingShown() {
        let model = model()
        model.toggleSort(1)
        #expect(model.text(.csv, everything: true) == "Route,CLS,Status\n/about,0.00,\"fine, nothing moved on this page during the whole scan\"\n/pricing,0.04,fixed\n/blog,0.31,open")
        model.select(TableCellPosition(row: 1, column: 0), extending: false)
        model.select(TableCellPosition(row: 2, column: 2), extending: true)
        #expect(model.text(.tsv, everything: false) == "/pricing\t0.04\tfixed\n/blog\t0.31\topen")
        #expect(model.text(.markdown, everything: false) == "| Route | CLS | Status |\n| :--- | ---: | :---: |\n| /pricing | 0.04 | **fixed** |\n| /blog | 0.31 | `open` |")
        model.copy(.markdown, everything: false)
        #expect(model.copied == .markdown)
        let providers = model.copySelectionProviders()
        #expect(providers.count == 1)
        #expect(model.copied == .tsv)
        #expect(copies.all.count == 1)
    }

    @Test func columnsResizeWithinBounds() {
        let model = model()
        model.resize(0, to: 5)
        #expect(model.widths[0] == TableViewerModel.minimumWidth)
        model.resize(1, to: 1e9)
        #expect(model.widths[1] == TableViewerModel.maximumWidth)
        model.resize(2, to: .nan)
        model.resize(9, to: 100)
        model.resize(2, to: 123.4)
        #expect(model.widths[2] == 123)
    }

    @Test func viewActionsReachTheModel() {
        let model = model()
        let header = TableViewerHeaderCell(model: model, column: 1)
        header.sort()
        #expect(model.sort == TableSort(column: 1, ascending: true))
        header.dragged(TableResizeDrag(translation: CGSize(width: 30, height: 0)))
        header.dragEnded(TableResizeDrag(translation: .zero))
        #expect(model.widths[1] == TableColumnLayout(measures: model.table.fullMeasures, bounds: TableColumnLayout.full).natural[1] + TableViewerModel.sortRoom + 30)
        let cell = TableViewerCell(model: model, position: TableCellPosition(row: 0, column: 0))
        var focused = 0
        let focusing = TableViewerCell(model: model, position: TableCellPosition(row: 0, column: 1), focus: { focused += 1 })
        focusing.click()
        #expect(focused == 1)
        cell.click()
        #expect(model.cursor == TableCellPosition(row: 0, column: 0))
        TableViewerCell(model: model, position: TableCellPosition(row: 1, column: 1)).select(extending: true)
        #expect(model.selection?.rows == 0...1)
        TableCopy(model: model, format: .csv, everything: true).run()
        #expect(model.copied == .csv)
        let sheet = TableViewerSheet(model: model)
        #expect(sheet.handle(FakeKeyPress(key: .downArrow, modifiers: [])) == .handled)
        #expect(sheet.handle(FakeKeyPress(key: KeyEquivalent("q"), modifiers: [])) == .ignored)
        let toolbar = TableViewerToolbar(model: model, filterFocus: FocusState<TableViewerSheet.Field?>().projectedValue)
        let items = NSHostingView(rootView: VStack { toolbar.copyItems(.tsv) })
        items.layoutSubtreeIfNeeded()
        #expect(items.fittingSize.height > 0)
        toolbar.focusGrid()
        #expect(toolbar.moveDown() == .handled)
        sheet.focusGrid()
        sheet.focusFilter()
        #expect(TableViewerSheet.droppedNote(model.table).contains("0 more rows"))
    }
}

struct TableResizeDrag: DragTranslation {
    let translation: CGSize
}

/// The host shows the full view as a sheet over a window, and Done's action closes it.
@MainActor
@Suite(.testWindows, .serialized)
struct TableViewerSheetWindowTests {
    struct OpensOnAppear: View {
        let table: MarkdownTable
        @Environment(\.tableOpener) private var opener

        var body: some View {
            Color.clear.onAppear(perform: open)
        }

        func open() {
            MarkdownTableView.open(table, with: opener)
        }
    }

    @Test(.timeLimit(.minutes(15)))
    func anOpenedTableShowsInASheet() async throws {
        let window = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(
            rootView: OpensOnAppear(table: TableSamples.table(TableSamples.narrow)).modifier(TableViewerHost(pasteboard: PasteboardWriter { _ in })))
        window.makeKeyAndOrderFront(nil)
        #expect(await eventually { window.attachedSheet != nil })
        window.attachedSheet.map { window.endSheet($0) }
    }
}

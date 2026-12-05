import Foundation
import SwiftUI
import Testing
@testable import MCUI

/// TBL1: GFM pipe tables parse into `MarkdownTable`.
struct MarkdownTableParserTests {
    static func table(_ source: String) -> MarkdownTable? {
        MD.table(MD.render(source).first)
    }

    static func rows(_ table: MarkdownTable?) -> [[String]] {
        guard let table else { return [] }
        return ([table.header] + table.rows).map { $0.map(\.plain) }
    }

    @Test func aTableHasItsHeaderAlignmentsAndRows() throws {
        let blocks = MD.render("""
        | Route | **Score** | Mid | Plain |
        |:------|------:|:-:|---|
        | /pricing | 31 | x | y |

        after
        """)
        let table = try #require(MD.table(blocks[0]))
        #expect(Self.rows(table) == [["Route", "Score", "Mid", "Plain"], ["/pricing", "31", "x", "y"]])
        #expect(table.alignments == [.leading, .trailing, .center, .none])
        #expect(table.header[1].text.runs.first?.inlinePresentationIntent == .stronglyEmphasized)
        #expect(table.header[1].source == "**Score**")
        #expect(MD.paragraph(blocks[1]) == "after")
    }

    @Test func missingCellsAreEmptyAndExtraCellsAreDropped() {
        let table = Self.table("| a | b |\n|---|---|\n| 1 |\n| 1 | 2 | 3 |")
        #expect(Self.rows(table) == [["a", "b"], ["1", ""], ["1", "2"]])
    }

    @Test func escapedPipesStayInTheirCell() {
        let table = Self.table("| a | b |\n|---|---|\n| x \\| y | `p \\| q` |")
        #expect(Self.rows(table) == [["a", "b"], ["x | y", "p | q"]])
        #expect(table?.rows[0][0].source == "x \\| y")
        #expect(table?.rows[0][1].text.runs.first?.inlinePresentationIntent == .code)
    }

    @Test func aPipeInsideInlineCodeDoesNotSplitTheCell() {
        let table = Self.table("| a | b |\n|---|---|\n| `x|y` | ``a`|`b`` |\n| `open | z |")
        #expect(Self.rows(table) == [["a", "b"], ["x|y", "a`|`b"], ["`open", "z"]])
        #expect(table?.rows[0][0].source == "`x\\|y`")
    }

    @Test func aTableNeedsNoOuterPipes() {
        let table = Self.table("name | size\n--- | ---:\nlog | 12")
        #expect(Self.rows(table) == [["name", "size"], ["log", "12"]])
        #expect(table?.alignments == [.none, .trailing])
    }

    @Test func aHeaderAndDelimiterOfDifferentWidthsAreNoTable() {
        #expect(MD.paragraph(MD.render("| a | b |\n|---|\n| 1 | 2 |").first) == "| a | b |\n|---|\n| 1 | 2 |")
    }

    @Test func aTableInsideAListEndsTheListAndFollowsIt() {
        let blocks = MD.render("- first\n  | a | b |\n  |---|---|\n  | 1 | 2 |\n- second")
        #expect(MD.items(blocks[0]) == ["first"])
        #expect(Self.rows(MD.table(blocks[1])) == [["a", "b"], ["1", "2"]])
        #expect(MD.items(blocks[2]) == ["second"])
    }

    @Test func aTableEndsAParagraphAndEndsAtAnotherBlock() {
        let blocks = MD.render("Intro:\n| a |\n| - |\n| 1 |\n# Next\n| b |\n| - |\nno pipe")
        #expect(MD.paragraph(blocks[0]) == "Intro:")
        #expect(Self.rows(MD.table(blocks[1])) == [["a"], ["1"]])
        #expect(blocks.count == 5)
        #expect(Self.rows(MD.table(blocks[3])) == [["b"]])
        #expect(MD.paragraph(blocks[4]) == "no pipe")
    }

    @Test func linksInCellsReadAsTextAndOpenNothing() {
        let table = Self.table("| a |\n|---|\n| [x](https://e.example) |")
        #expect(table?.rows[0][0].plain == "x [https://e.example]")
        #expect(table?.rows[0][0].text.runs.allSatisfy { $0.link == nil } == true)
    }

    @Test func plainCellsRenderAsTheParserWould() {
        for text in ["plain words", "12.5", "www.example.com", "WWW.x.org", "a-b (c) #3", "日本語"] {
            #expect(MarkdownInline.renderCell(text) == MarkdownInline.render(text), "\(text)")
        }
        #expect(MarkdownInline.renderCell("**b**") == MarkdownInline.render("**b**"))
    }

    @Test func columnsRowsAndCellsAreCapped() throws {
        let columns = MarkdownRenderer.Limits.tableColumns + 3
        let header = (0..<columns).map { "c\($0)" }.joined(separator: " | ")
        let rule = (0..<columns).map { _ in "-" }.joined(separator: " | ")
        let long = String(repeating: "w", count: MarkdownRenderer.Limits.tableCell + 10)
        let rows = (0..<(MarkdownRenderer.Limits.tableRows + 5)).map { $0 == 0 ? "| \(long) |" : "| r\($0) |" }
        let table = try #require(Self.table(([header, rule] + rows).joined(separator: "\n")))
        #expect(table.columnCount == MarkdownRenderer.Limits.tableColumns)
        #expect(table.droppedColumns == 3)
        #expect(table.rows.count == MarkdownRenderer.Limits.tableRows)
        #expect(table.droppedRows == 5)
        #expect(table.totalRows == MarkdownRenderer.Limits.tableRows + 5)
        #expect(table.rows[0][0].plain.count == MarkdownRenderer.Limits.tableCell)
        #expect(table.rows[0][0].plain.hasSuffix("…"))
        #expect(table.inlineRowCount == MarkdownTable.inlineRows)
    }

    @Test func hostileCellsAreSanitizedAndBounded() {
        let table = Self.table("| a\u{202E}b | \u{1B}[31mred |\n|---|---|\n| 👩‍👩‍👧 é | |")
        // The sanitizer takes the override, the escape sequence and the joiners out.
        #expect(Self.rows(table) == [["ab", "red"], ["👩👩👧 é", ""]])
        #expect(MarkdownTableRow.cells("|") == [""])
        #expect(MarkdownTableRow.cells("||") == [""])
        #expect(MarkdownTableRow.cells("a\\") == ["a\\"])
        // Many unmatched backtick runs stay linear and literal.
        let ticks = (1...300).map { String(repeating: "`", count: $0) }.joined(separator: " | ")
        #expect(MarkdownTableRow.cells(Substring(ticks)).count == 300)
    }

    @Test func measuresCountWideCharactersTwice() throws {
        let table = try #require(Self.table("| name | 日本 |\n|---|---|\n| a longer cell | x |"))
        #expect(table.inlineMeasures == [.init(natural: 13, word: 6), .init(natural: 4, word: 4)])
        #expect(table.fullMeasures == table.inlineMeasures)
        let long = try #require(Self.table("| a |\n|---|\n" + (0..<30).map { $0 == 25 ? "| a much longer cell |" : "| b |" }.joined(separator: "\n")))
        #expect(long.inlineMeasures[0].natural == 1)
        #expect(long.fullMeasures[0].natural == 18)
    }

    /// A table that arrives in pieces renders, at every step, as the whole renderer does,
    /// including a paragraph or a list that a table's delimiter row ends.
    @Test func aStreamedTableRendersAsTheWholeRendererDoes() {
        let source = "Intro\n| a | b |\n|---|--:|\n| 1 | 2 |\n| 3 | 4 |\n\n- item\n| c |\n| - |\n| 5 |\n\nafter\n"
        var stream = StreamingMarkdown()
        var text = ""
        for char in source {
            text.append(char)
            #expect(stream.update(text).blocks == MarkdownRenderer.render(text), "\(text.debugDescription)")
        }
        #expect(stream.closedCount > 0)
    }

    @Test func withoutLinksKeepsATableInert() throws {
        let table = try #require(Self.table("| a |\n|---|\n| 1 |"))
        #expect(MarkdownBlock.table(table).withoutLinks == .table(table))
        #expect(PlanCardModel.inert(.table(table)) == .table(table))
        #expect(PlanFidelity.visible([.table(table)]) == "a\n1\n")
    }
}

/// Copying a table: Markdown, CSV and TSV, exactly.
struct TableExportTests {
    static let source = """
    | Name | Note | Score |
    |:--|:-:|--:|
    | **a** | x, "y" | 3 |
    | b \\| c | =SUM(A1) | -4 |
    """

    var table: MarkdownTable { MarkdownTableParserTests.table(Self.source)! }

    @Test func markdownKeepsSourcesAlignmentAndEscapes() {
        #expect(TableExport.markdown(table) == """
        | Name | Note | Score |
        | :--- | :---: | ---: |
        | **a** | x, "y" | 3 |
        | b \\| c | =SUM(A1) | -4 |
        """)
        let plain = MarkdownTableParserTests.table("| a |\n|---|\n| 1 |")!
        #expect(TableExport.markdown(plain) == "| a |\n| --- |\n| 1 |")
    }

    @Test func csvQuotesAndGuardsFormulas() {
        let text = TableExport.text(table, rows: [0, 1], columns: [0, 1, 2], format: .csv, header: true)
        #expect(text == "Name,Note,Score\na,\"x, \"\"y\"\"\",3\nb | c,'=SUM(A1),-4")
    }

    @Test func aListItemOrARuleEndsATable() {
        for line in ["- item", "* item | x", "1. one | x", "---", "* * *"] {
            #expect(!MarkdownTableRow.continues(Substring(line)))
        }
        #expect(MarkdownTableRow.continues("| a | b |"))
        #expect(MarkdownTableRow.continues("a | -b"))
    }

    @Test func tsvJoinsWithTabsAndFlattensBreaks() {
        let text = TableExport.text(table, rows: [1], columns: [1, 2], format: .tsv, header: false)
        #expect(text == "'=SUM(A1)\t-4")
        #expect(TableExport.tsvField("a\tb\nc") == "a b c")
        #expect(TableExport.tsvField("say \"hi\"\tnow") == "\"say \"\"hi\"\" now\"")
        #expect(TableExport.line(of: ["=1+1", "a\"b"], format: .tsv) == "'=1+1\t\"a\"\"b\"")
        #expect(TableExport.csvField("a\nb") == "\"a\nb\"")
        #expect(TableExport.guarded("@x") == "'@x")
        #expect(TableExport.guarded("+5") == "+5")
        #expect(TableExport.guarded("") == "")
        #expect(TableExport.Format.allCases.map(\.title) == ["Markdown", "CSV", "TSV"])
    }

    @Test func markdownOfAPartHasItsColumnsHeader() {
        let text = TableExport.text(table, rows: [1], columns: [2], format: .markdown, header: false)
        #expect(text == "| Score |\n| ---: |\n| -4 |")
    }
}

/// Sorting is numeric-aware, stable, empty cells last.
struct TableSortTests {
    static let table = MarkdownTableParserTests.table("""
    | v |
    |---|
    | 10 |
    | file10 |
    | 2 |
    |  |
    | file2 |
    | -1,000.5 |
    | 12% |
    | $3 |
    | 2 |
    """)!

    func sorted(_ ascending: Bool) -> [String] {
        TableSort(column: 0, ascending: ascending).ordered(Array(Self.table.rows.indices), in: Self.table)
            .map { Self.table.rows[$0][0].plain }
    }

    @Test func ascendingThenDescending() {
        #expect(sorted(true) == ["-1,000.5", "2", "2", "$3", "10", "12%", "file2", "file10", ""])
        #expect(sorted(false) == ["file10", "file2", "12%", "10", "$3", "2", "2", "-1,000.5", ""])
    }

    @Test func aHeaderClickCyclesAscendingDescendingOff() {
        let first = TableSort.next(after: nil, column: 1)
        #expect(first == TableSort(column: 1, ascending: true))
        let second = TableSort.next(after: first, column: 1)
        #expect(second == TableSort(column: 1, ascending: false))
        #expect(TableSort.next(after: second, column: 1) == nil)
        #expect(TableSort.next(after: second, column: 0) == TableSort(column: 0, ascending: true))
    }

    @Test func numbersAreReadStrictly() {
        #expect(TableSort.number("+7") == 7)
        #expect(TableSort.number("−2") == -2)
        #expect(TableSort.number("1e400") == nil)
        #expect(TableSort.number(String(repeating: "9", count: 41)) == nil)
        #expect(TableSort.number(".") == nil)
        #expect(TableSort.number("") == nil)
        #expect(TableSort.number("Infinity") == nil)
        #expect(TableSort.compare(.init(""), .init(""), ascending: true) == .orderedSame)
        #expect(TableSort.compare(.init("1"), .init("1"), ascending: false) == .orderedSame)
    }
}

/// Column widths follow the content, between a minimum and a maximum.
struct TableColumnLayoutTests {
    let layout = TableColumnLayout(
        measures: [.init(natural: 4, word: 4), .init(natural: 100, word: 10), .init(natural: 30, word: 30)],
        bounds: TableColumnLayout.inline)

    @Test func naturalAndMinimumWidthsAreBounded() {
        #expect(layout.natural == [56, 320, 226])
        #expect(layout.minimum == [56, 86, 226])
    }

    @Test func widthsFitTheRoomOrScroll() {
        #expect(layout.widths(in: nil) == layout.natural)
        #expect(layout.widths(in: 1_000) == layout.natural)
        #expect(layout.widths(in: 300) == layout.minimum)
        // 486 of room: the 234 points between minimum (368) and natural (602) go half to
        // the one column that wants more.
        #expect(layout.widths(in: 485) == [56, 203, 226])
    }
}

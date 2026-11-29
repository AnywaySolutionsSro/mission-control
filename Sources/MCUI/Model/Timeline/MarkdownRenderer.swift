import Foundation
import MCProtocol

/// Turns an assistant's untrusted Markdown into inert `MarkdownBlock`s. Pure and
/// thread-safe; `cache` remembers recent results by content hash.
///
/// The source is sanitized first (`TextSanitizer.multiline`), then split into blocks by
/// a small line-based parser (paragraphs, ATX headings, bullet and numbered lists, fenced
/// code, block quotes, rules, pipe tables as aligned code). Each block's inline text goes
/// through `MarkdownInline`, which neutralizes links, images and HTML. Everything is
/// bounded: source length, block count, inline text, code size, line length, nesting.
public enum MarkdownRenderer {
    public enum Limits {
        /// UTF-8 bytes of source read; the rest is cut with `…`.
        public static let sourceBytes = 65_536
        /// Blocks drawn, counting each list item; beyond, the truncation notice.
        public static let blocks = 400
        public static let inline = 16_384
        public static let code = 32_768
        public static let codeLine = 2_000
        public static let listItems = 200
        public static let listDepth = 3
        public static let language = 24
        public static let url = 120
        public static let tableColumns = 12
        public static let tableCell = 40
    }

    public static let truncationNotice = "… (truncated, see the terminal)"
    public static let tableLanguage = "table"
    /// A tab counts as four spaces for indentation and in code.
    static let tabSpaces = "    "

    /// The shared cache the views use.
    public static let cache = MarkdownCache()

    public static func render(_ source: String) -> [MarkdownBlock] {
        let text = TextSanitizer.multiline(source, maxBytes: Limits.sourceBytes)
            .replacingOccurrences(of: "\t", with: tabSpaces)
        var parser = MarkdownBlockParser(lines: text.split(separator: "\n", omittingEmptySubsequences: false))
        return parser.parse()
    }
}

/// The block pass of `MarkdownRenderer`.
struct MarkdownBlockParser {
    let lines: [Substring]
    private var index = 0
    private var blocks: [MarkdownBlock] = []
    private var weight: Int
    /// The lines each block was read from, one range per block parsed (the truncation
    /// notice has none). `StreamingMarkdown` reads them to tell which blocks are closed.
    private(set) var spans: [Range<Int>] = []
    /// Where parsing stopped: the line the truncation notice replaced, else `lines.count`.
    private(set) var stoppedAt: Int

    /// `weight` is what the blocks before `lines` already count towards `Limits.blocks`.
    init(lines: [Substring], weight: Int = 0) {
        self.lines = lines
        self.weight = weight
        stoppedAt = lines.count
    }

    /// The block limit was reached: the last block is the truncation notice.
    var isTruncated: Bool { stoppedAt < lines.count }

    mutating func parse() -> [MarkdownBlock] {
        while index < lines.count {
            guard !MarkdownLine.isBlank(lines[index]) else {
                index += 1
                continue
            }
            guard weight < MarkdownRenderer.Limits.blocks else {
                blocks.append(.paragraph(MarkdownInline.muted(MarkdownRenderer.truncationNotice)))
                stoppedAt = index
                break
            }
            let start = index
            parseBlock()
            spans.append(start..<index)
        }
        return blocks
    }

    /// What `block` counts towards `Limits.blocks`: each list item, else one.
    static func weight(of block: MarkdownBlock) -> Int {
        switch block {
        case .bulletList(let items), .numberedList(_, let items): items.count
        default: 1
        }
    }

    private mutating func append(_ block: MarkdownBlock) {
        blocks.append(block)
        weight += Self.weight(of: block)
    }

    private mutating func parseBlock() {
        let line = lines[index]
        if let fence = MarkdownLine.fence(line) {
            parseCode(fence)
        } else if let heading = MarkdownLine.heading(line) {
            append(.heading(level: heading.level, MarkdownInline.render(heading.text)))
            index += 1
        } else if MarkdownLine.isRule(line) {
            append(.rule)
            index += 1
        } else if MarkdownLine.quoteContent(line) != nil {
            parseQuote()
        } else if let item = MarkdownLine.listItem(line) {
            parseList(item)
        } else if index + 1 < lines.count, line.contains("|"), MarkdownLine.isDelimiterRow(lines[index + 1]) {
            parseTable()
        } else {
            parseParagraph()
        }
    }

    /// True when `line` ends a paragraph: a blank line or the start of another block.
    private func interrupts(_ line: Substring) -> Bool {
        MarkdownLine.isBlank(line) || MarkdownLine.fence(line) != nil || MarkdownLine.heading(line) != nil
            || MarkdownLine.isRule(line) || MarkdownLine.quoteContent(line) != nil
            || MarkdownLine.listItem(line) != nil
    }

    private mutating func parseParagraph() {
        var parts = [lines[index].drop { $0 == " " }]
        index += 1
        while index < lines.count, !interrupts(lines[index]) {
            parts.append(lines[index].drop { $0 == " " })
            index += 1
        }
        append(.paragraph(MarkdownInline.render(MarkdownLine.trimmed(parts.joined(separator: "\n")))))
    }

    private mutating func parseQuote() {
        var parts: [Substring] = []
        while index < lines.count, let content = MarkdownLine.quoteContent(lines[index]) {
            parts.append(content)
            index += 1
        }
        append(.quote(MarkdownInline.render(MarkdownLine.trimmed(parts.joined(separator: "\n")))))
    }

    private mutating func parseCode(_ fence: MarkdownLine.Fence) {
        index += 1
        var code = MarkdownCodeText()
        while index < lines.count {
            let line = lines[index]
            index += 1
            if fence.closes(line) { break }
            let indent = min(fence.indent, MarkdownLine.leadingSpaces(line))
            code.append(line.dropFirst(indent))
        }
        append(.code(language: fence.language, text: code.text))
    }

    private mutating func parseList(_ first: MarkdownLine.ListItem) {
        var list = MarkdownListBuilder(first: first)
        index += 1
        while index < lines.count {
            let line = lines[index]
            if MarkdownLine.isBlank(line) {
                guard let next = nextNonBlank(after: index), belongs(lines[next], to: list) else { break }
                index = next
                continue
            }
            if !MarkdownLine.isRule(line), let item = MarkdownLine.listItem(line) {
                guard list.add(item) else { break }
            } else if MarkdownLine.fence(line) != nil {
                break
            } else if MarkdownLine.leadingSpaces(line) > list.baseIndent || !interrupts(line) {
                list.continueItem(line)
            } else {
                break
            }
            index += 1
        }
        append(list.finish())
    }

    /// After a blank line a list goes on only with another item or an indented line.
    private func belongs(_ line: Substring, to list: MarkdownListBuilder) -> Bool {
        MarkdownLine.listItem(line) != nil || MarkdownLine.leadingSpaces(line) > list.baseIndent
    }

    private func nextNonBlank(after start: Int) -> Int? {
        lines[(start + 1)...].firstIndex { !MarkdownLine.isBlank($0) }
    }

    private mutating func parseTable() {
        var rows = [MarkdownLine.cells(lines[index])]
        index += 2
        while index < lines.count, !MarkdownLine.isBlank(lines[index]), lines[index].contains("|") {
            rows.append(MarkdownLine.cells(lines[index]))
            index += 1
        }
        append(.code(language: MarkdownRenderer.tableLanguage, text: MarkdownTable.layout(rows)))
    }
}

/// Code text bounded by `Limits.code` characters and `Limits.codeLine` per line.
struct MarkdownCodeText {
    static let cutLine = "… (truncated)"

    private var lines: [String] = []
    private var count = 0
    private var truncated = false

    mutating func append(_ line: Substring) {
        guard !truncated else { return }
        let bounded = MarkdownInline.bound(String(line), to: MarkdownRenderer.Limits.codeLine)
        let room = MarkdownRenderer.Limits.code - count
        guard bounded.count <= room else {
            lines.append(String(bounded.prefix(max(room, 0))))
            truncated = true
            return
        }
        lines.append(bounded)
        count += bounded.count + 1
    }

    var text: String {
        (lines + (truncated ? [Self.cutLine] : [])).joined(separator: "\n")
    }
}

/// Lays a pipe table out as aligned monospaced text.
enum MarkdownTable {
    static let gap = "  "
    static let ruleMark = "─"

    static func layout(_ rows: [[String]]) -> String {
        let columns = min(rows[0].count, MarkdownRenderer.Limits.tableColumns)
        var code = MarkdownCodeText()
        let cells = rows.map { row in
            (0..<columns).map { column in
                column < row.count ? cell(row[column]) : ""
            }
        }
        let widths = (0..<columns).map { column in cells.reduce(0) { max($0, $1[column].count) } }
        for (number, row) in cells.enumerated() {
            code.append(Substring(line(row, widths: widths)))
            if number == 0 {
                code.append(Substring(widths.map { String(repeating: ruleMark, count: max($0, 1)) }.joined(separator: gap)))
            }
        }
        return code.text
    }

    private static func cell(_ text: String) -> String {
        MarkdownInline.bound(MarkdownInline.plainText(text).replacingOccurrences(of: "\n", with: " "),
                             to: MarkdownRenderer.Limits.tableCell)
    }

    private static func line(_ row: [String], widths: [Int]) -> String {
        let padded = zip(row, widths).map { $0 + String(repeating: " ", count: $1 - $0.count) }
        let joined = padded.joined(separator: gap)
        return String(joined.reversed().drop { $0 == " " }.reversed())
    }
}

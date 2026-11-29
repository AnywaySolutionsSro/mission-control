import Foundation

/// Classifies single lines of (already sanitized) Markdown for `MarkdownRenderer`.
/// A small, line-based subset of CommonMark: ATX headings, thematic breaks, block
/// quotes, bullet and numbered list items, code fences and pipe-table delimiter rows.
enum MarkdownLine {
    /// The most indentation a heading, rule or quote may have (CommonMark).
    static let maxIndent = 3
    static let maxOrdinalDigits = 9

    static func leadingSpaces(_ line: Substring) -> Int {
        line.prefix { $0 == " " }.count
    }

    static func isBlank(_ line: Substring) -> Bool {
        line.allSatisfy(\.isWhitespace)
    }

    static func trimmed(_ text: some StringProtocol) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The line without up to `maxIndent` leading spaces, or nil if it is indented more.
    static func unindented(_ line: Substring) -> Substring? {
        let indent = leadingSpaces(line)
        return indent <= maxIndent ? line.dropFirst(indent) : nil
    }

    /// `# Title` … `###### Title`, with any closing `#`s removed.
    static func heading(_ line: Substring) -> (level: Int, text: String)? {
        guard let rest = unindented(line) else { return nil }
        let level = rest.prefix { $0 == "#" }.count
        let after = rest.dropFirst(level)
        guard (1...6).contains(level), after.isEmpty || after.first == " " else { return nil }
        var text = trimmed(after)
        let closing = text.reversed().prefix { $0 == "#" }.count
        if closing == text.count {
            text = ""
        } else if closing > 0, text.dropLast(closing).last == " " {
            text = trimmed(text.dropLast(closing))
        }
        return (level, text)
    }

    /// `---`, `***` or `___` (three or more, spaces allowed between).
    static func isRule(_ line: Substring) -> Bool {
        guard let rest = unindented(line) else { return false }
        let marks = rest.filter { $0 != " " }
        guard let first = marks.first, "-*_".contains(first), marks.count >= 3 else { return false }
        return marks.allSatisfy { $0 == first }
    }

    /// The text of a `>` line with every level of `>` removed (nested quotes flatten).
    static func quoteContent(_ line: Substring) -> Substring? {
        guard var rest = unindented(line), rest.first == ">" else { return nil }
        while rest.first == ">" {
            rest = rest.dropFirst()
            if rest.first == " " { rest = rest.dropFirst() }
        }
        return rest
    }

    /// A list item's marker: `-`, `*`, `+`, or `1.` / `1)`, followed by a space or the end.
    struct ListItem: Equatable {
        let indent: Int
        let ordered: Bool
        let number: Int
        let content: Substring
    }

    static func listItem(_ line: Substring) -> ListItem? {
        let indent = leadingSpaces(line)
        let rest = line.dropFirst(indent)
        if let first = rest.first, "-*+".contains(first) {
            return item(indent: indent, ordered: false, number: 1, after: rest.dropFirst())
        }
        let digits = rest.prefix { $0.isASCII && $0.isNumber }
        let after = rest.dropFirst(digits.count)
        guard (1...maxOrdinalDigits).contains(digits.count), let delimiter = after.first, ".)".contains(delimiter),
              let number = Int(digits) else { return nil }
        return item(indent: indent, ordered: true, number: number, after: after.dropFirst())
    }

    private static func item(indent: Int, ordered: Bool, number: Int, after: Substring) -> ListItem? {
        guard after.isEmpty || after.first == " " else { return nil }
        return ListItem(indent: indent, ordered: ordered, number: number, content: after.drop { $0 == " " })
    }

    /// An opening code fence: three or more backticks or tildes, at any indentation.
    struct Fence: Equatable {
        let indent: Int
        let mark: Character
        let length: Int
        let language: String?
        /// The info string after the opening run, trimmed, exactly as parsed.
        let info: String

        /// True when `line` is this fence's closing line.
        func closes(_ line: Substring) -> Bool {
            let rest = line.drop { $0 == " " }
            let run = rest.prefix { $0 == mark }.count
            return run >= length && MarkdownLine.isBlank(rest.dropFirst(run))
        }
    }

    static func fence(_ line: Substring) -> Fence? {
        let indent = leadingSpaces(line)
        let rest = line.dropFirst(indent)
        guard let mark = rest.first, mark == "`" || mark == "~" else { return nil }
        let length = rest.prefix { $0 == mark }.count
        let info = trimmed(rest.dropFirst(length))
        guard length >= 3, mark == "~" || !info.contains("`") else { return nil }
        return Fence(indent: indent, mark: mark, length: length, language: language(info), info: info)
    }

    /// The info string's first word when it looks like a language name, else nil.
    static func language(_ info: String) -> String? {
        let word = info.prefix { $0 != " " }
        let allowed = word.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "+#._-".contains($0)) }
        guard !word.isEmpty, allowed, word.count <= MarkdownRenderer.Limits.language else { return nil }
        return String(word)
    }

    /// The cells of a pipe-table row, outer pipes removed.
    static func cells(_ line: Substring) -> [String] {
        var row = Substring(trimmed(line))
        if row.first == "|" { row = row.dropFirst() }
        if row.last == "|" { row = row.dropLast() }
        return row.split(separator: "|", omittingEmptySubsequences: false).map { trimmed($0) }
    }

    /// `| --- | :-: |`: the row under a table's header.
    static func isDelimiterRow(_ line: Substring) -> Bool {
        guard line.contains("|") else { return false }
        return cells(line).allSatisfy { cell in
            let dashes = cell.drop { $0 == ":" }.reversed().drop { $0 == ":" }
            return !dashes.isEmpty && dashes.allSatisfy { $0 == "-" }
        }
    }
}

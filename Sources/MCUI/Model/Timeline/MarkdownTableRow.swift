import Foundation

/// Splits single lines of a GFM pipe table into cells.
///
/// - Outer pipes are optional: `a | b` and `| a | b |` are the same row.
/// - `\|` is a pipe inside a cell, also inside inline code (GFM).
/// - A pipe inside a code span that closes on the same line does not split the cell either
///   (`` `a|b` ``): models write it so. A backtick run with no closing run is literal text.
///
/// Linear in the line's length: the backtick runs are indexed once.
enum MarkdownTableRow {
    /// The cells of a row, trimmed, each cell's source as written (escapes kept).
    static func cells(_ line: Substring) -> [String] {
        let chars = Array(MarkdownLine.trimmed(line))
        var start = 0
        if chars.first == "|" { start = 1 }
        let closers = closingRuns(chars, from: start)
        var cells: [String] = []
        var current: [Character] = []
        var endedOnPipe = false
        var index = start
        while index < chars.count {
            let char = chars[index]
            endedOnPipe = false
            if char == "\\", index + 1 < chars.count, chars[index + 1] == "|" {
                current += ["\\", "|"]
                index += 2
            } else if char == "`" {
                let end = closers[index] ?? (index + runLength(chars, at: index))
                current += chars[index..<end]
                index = end
            } else if char == "|" {
                cells.append(MarkdownLine.trimmed(String(current)))
                current = []
                endedOnPipe = true
                index += 1
            } else {
                current.append(char)
                index += 1
            }
        }
        if !endedOnPipe || cells.isEmpty { cells.append(MarkdownLine.trimmed(String(current))) }
        return cells
    }

    /// For each opening backtick run (by its first index) that has a closing run of the same
    /// length later on the line: the index just past the closing run.
    static func closingRuns(_ chars: [Character], from start: Int) -> [Int: Int] {
        var runs: [(start: Int, length: Int)] = []
        var index = start
        while index < chars.count {
            if chars[index] == "`" {
                let length = runLength(chars, at: index)
                runs.append((index, length))
                index += length
            } else {
                index += chars[index] == "\\" ? 2 : 1
            }
        }
        var result: [Int: Int] = [:]
        var open: [Int: Int] = [:]
        // Paired left to right: a run opens, the next run of its length closes it, and the
        // runs between are inside the span.
        var insideUntil = -1
        for (number, run) in runs.enumerated() where run.start >= insideUntil {
            if let next = nextRun(after: number, length: run.length, in: runs, cache: &open) {
                result[run.start] = runs[next].start + run.length
                insideUntil = runs[next].start + run.length
            }
        }
        return result
    }

    /// The first run after `number` with `length`, by a forward pointer per length.
    private static func nextRun(after number: Int, length: Int, in runs: [(start: Int, length: Int)], cache: inout [Int: Int]) -> Int? {
        var candidate = max(cache[length] ?? 0, number + 1)
        while candidate < runs.count, runs[candidate].length != length {
            candidate += 1
        }
        cache[length] = candidate
        return candidate < runs.count ? candidate : nil
    }

    static func runLength(_ chars: [Character], at index: Int) -> Int {
        chars[index...].prefix { $0 == "`" }.count
    }

    /// `| --- | :-: |`: the row under a table's header.
    static func isDelimiterRow(_ line: Substring) -> Bool {
        guard line.contains("|") else { return false }
        return cells(line).allSatisfy { alignmentCell($0) != nil }
    }

    /// A delimiter cell's alignment; nil when it is not one.
    static func alignmentCell(_ cell: String) -> MarkdownTable.Alignment? {
        let leading = cell.hasPrefix(":")
        let trailing = cell.count > 1 && cell.hasSuffix(":")
        let dashes = cell.dropFirst(leading ? 1 : 0).dropLast(trailing ? 1 : 0)
        guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else { return nil }
        switch (leading, trailing) {
        case (true, true): return .center
        case (true, false): return .leading
        case (false, true): return .trailing
        case (false, false): return MarkdownTable.Alignment.none
        }
    }

    /// The alignment of a cell of a delimiter row already checked by `isDelimiterRow`.
    static func alignment(_ cell: String) -> MarkdownTable.Alignment {
        alignmentCell(cell) ?? .none
    }

    /// True when `lines[index]` and the line after it begin a table: a row with a pipe, then
    /// a delimiter row with as many cells (GFM).
    static func startsTable(_ lines: [Substring], at index: Int) -> Bool {
        guard index + 1 < lines.count, lines[index].contains("|"), isDelimiterRow(lines[index + 1]) else { return false }
        return cells(lines[index]).count == cells(lines[index + 1]).count
    }

    /// True when `line` goes on with the table above it: not blank, with a pipe, and no
    /// other block's start.
    static func continues(_ line: Substring) -> Bool {
        !MarkdownLine.isBlank(line) && line.contains("|") && MarkdownLine.fence(line) == nil
            && MarkdownLine.heading(line) == nil && MarkdownLine.quoteContent(line) == nil
    }

    /// `text` with each `\|` made a plain pipe.
    static func unescaped(_ text: String) -> String {
        text.replacingOccurrences(of: "\\|", with: "|")
    }

    /// `text` with each pipe escaped (`\|`), an escaped one kept as it is.
    static func escaped(_ text: String) -> String {
        var output = ""
        var previous: Character?
        for char in text {
            if char == "|", previous != "\\" { output.append("\\") }
            output.append(char)
            previous = char
        }
        return output
    }
}

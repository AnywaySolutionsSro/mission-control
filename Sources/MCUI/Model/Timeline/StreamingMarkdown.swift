import Foundation
import MCProtocol
import Synchronization

/// Renders a reply that grows, parsing only what can still change (spec §8a.2).
///
/// Every `update` returns exactly what `MarkdownRenderer.render` returns for the same text.
/// The blocks are kept in two arrays: the closed ones, which more text can no longer change,
/// and the open tail. While the text only grows, an update sanitizes and parses the tail
/// alone, so its cost follows the open block, not the reply. Any other change (a rewritten
/// reply) starts over.
///
/// A block is closed when the parser read nothing at or after the last line to make it:
/// - a list, when the block after it starts before the last line (a list reads ahead over
///   blank lines to the next block's first line);
/// - any other block, when the line that ended it comes before the last line;
/// - and, when a table follows the block, only once the table's delimiter row (the line
///   after the table's first) comes before the last line.
///
/// The last line can still grow into anything, so nothing that depends on it is closed.
///
/// Closing needs the tail's lines to be the source's lines. That holds while the text has no
/// escape introducer and no line break other than a line feed. Text with one is still
/// rendered correctly, but nothing after the last closed block closes any more: each update
/// then parses from there (bounded by `MarkdownRenderer.Limits.sourceBytes`). A source over
/// that limit is rendered whole; once the sanitizer cut it, text added to it is not rendered
/// again, because nothing drawn can change.
struct StreamingMarkdown {
    /// The blocks more text can no longer change. Only ever appended to between resets, so
    /// a rendering that holds this array is not copied when the tail changes.
    private(set) var closed: [MarkdownBlock] = []
    /// The blocks after them: parsed again on every change.
    private(set) var open: [MarkdownBlock] = []
    /// Changes whenever the closed blocks are thrown away; unique in the process. Two
    /// renderings with one generation share their closed blocks.
    private(set) var generation = StreamingMarkdown.nextGeneration()
    /// The text of the last update.
    private(set) var source = ""
    /// UTF-8 bytes of source the last update sanitized and parsed.
    private(set) var lastParsedBytes = 0

    /// Closed blocks, then the open tail. Builds a new array: for tests and one-off use.
    var blocks: [MarkdownBlock] { closed + open }
    var closedCount: Int { closed.count }

    /// Where the open tail starts in `source`, in UTF-8 bytes.
    private var committed = 0
    /// What the closed blocks count towards `MarkdownRenderer.Limits.blocks`.
    private var weight = 0
    /// How much of `source` was checked by `isPlain`.
    private var scanned = 0
    /// No escape introducer and no line break but a line feed so far.
    private var isPlain = true
    /// The block limit was reached with every block closed: nothing more is drawn.
    private var isCapped = false
    /// The source was past the size limit and rendered whole.
    private var isWhole = false
    /// The whole source was cut by the sanitizer: text added to it changes nothing.
    private var isCut = false

    private static let generations = Atomic<Int>(0)
    /// Sanitized in front of a tail: a visible character, so the sanitizer keeps what
    /// follows, and a line break, so the tail starts a line as it does in the source.
    private static let sentinel = "X\n"
    private static let lineFeed = UInt8(ascii: "\n")

    static func nextGeneration() -> Int {
        generations.add(1, ordering: .relaxed).newValue
    }

    /// The blocks of `text`, and how many of them this update parsed.
    mutating func update(_ text: String) -> (blocks: [MarkdownBlock], reparsed: Int) {
        let reparsed = advance(to: text)
        return (blocks, reparsed)
    }

    /// Moves on to `text` and returns how many blocks that parsed. `closed` and `open` are
    /// then the blocks of `text`.
    mutating func advance(to text: String) -> Int {
        guard text != source else { return 0 }
        let grows = Self.extends(text, source)
        guard text.utf8.count <= MarkdownRenderer.Limits.sourceBytes else { return renderWhole(text, grows: grows) }
        if isWhole || !grows {
            reset()
        }
        isPlain = isPlain && Self.isPlain(text, from: scanned)
        scanned = text.utf8.count
        source = text
        guard !isCapped else { return 0 }
        return parseTail()
    }

    // MARK: Parsing

    private mutating func reset() {
        closed = []
        open = []
        generation = Self.nextGeneration()
        committed = 0
        weight = 0
        scanned = 0
        isPlain = true
        isCapped = false
        isWhole = false
        isCut = false
    }

    /// A source past the limit is cut by the sanitizer, so no part of it is known to be
    /// stable and it is rendered whole. Once it was cut, text added to it cannot change
    /// what is drawn (the sanitizer stops reading at the limit), as long as no escape
    /// introducer could still reach back: then nothing is rendered again.
    private mutating func renderWhole(_ text: String, grows: Bool) -> Int {
        let wasPlain = grows && isPlain && Self.isPlain(text, from: scanned)
        if isWhole, isCut, wasPlain {
            scanned = text.utf8.count
            source = text
            return 0
        }
        reset()
        isWhole = true
        isPlain = Self.isPlain(text, from: 0)
        scanned = text.utf8.count
        source = text
        lastParsedBytes = MarkdownRenderer.Limits.sourceBytes
        isCut = Self.isCut(text)
        open = MarkdownRenderer.render(text)
        return open.count
    }

    /// True when the sanitizer cuts `text` at the renderer's limit.
    static func isCut(_ text: String) -> Bool {
        let limit = MarkdownRenderer.Limits.sourceBytes
        return TextSanitizer.multiline(text, maxBytes: limit) != TextSanitizer.multiline(text, maxBytes: text.utf8.count)
    }

    private mutating func parseTail() -> Int {
        let tail = Self.suffix(of: source, from: committed)
        lastParsedBytes = tail.utf8.count
        let clean = Self.sanitized(tail, isStart: committed == 0)
        var parser = MarkdownBlockParser(
            lines: clean.text.split(separator: "\n", omittingEmptySubsequences: false), weight: weight)
        open = parser.parse()
        let parsed = open.count
        let closing = isPlain ? Self.closedPrefix(of: open, parser: parser) : (count: 0, resume: 0)
        if let offset = closing.count > 0 ? Self.offset(ofLine: closing.resume + clean.skippedLines, in: tail) : nil {
            weight = open[..<closing.count].reduce(weight) { $0 + MarkdownBlockParser.weight(of: $1) }
            closed.append(contentsOf: open[..<closing.count])
            open.removeFirst(closing.count)
            committed += offset
        }
        isCapped = isPlain && parser.isTruncated && open.count == 1
        return parsed
    }

    /// How many of `parsed`, from the start, more text can no longer change, and the line
    /// the first open block (or the truncation notice) starts at.
    static func closedPrefix(of parsed: [MarkdownBlock], parser: MarkdownBlockParser) -> (count: Int, resume: Int) {
        let last = parser.lines.count - 1
        let starts = parser.spans.map(\.lowerBound) + [parser.stoppedAt]
        var closed = 0
        for (number, span) in parser.spans.enumerated() {
            let next = starts[number + 1]
            // A table that follows was told apart by its delimiter row, the line after `next`.
            let ahead = number + 1 < parser.spans.count && parsed[number + 1].isTable ? next + 1 : 0
            let readTo = max(parsed[number].isList ? next : span.upperBound, ahead)
            guard next < parser.lines.count, readTo < last else { break }
            closed = number + 1
        }
        return (closed, starts[closed])
    }

    // MARK: Text

    /// The tail as the renderer would see it inside the whole source: sanitized behind a
    /// sentinel (a character and a line break), so leading whitespace (a list's or a code
    /// line's indentation) is kept as it is after a line break. At the start of the source the leading whitespace goes, as
    /// the sanitizer trims it; `skippedLines` counts the line breaks that went with it.
    static func sanitized(_ tail: String, isStart: Bool) -> (text: String, skippedLines: Int) {
        let clean = TextSanitizer.multiline(sentinel + tail, maxBytes: tail.utf8.count + sentinel.utf8.count)
        var scalars = Substring(clean).unicodeScalars.dropFirst(sentinel.unicodeScalars.count)
        var skipped = 0
        while isStart, let first = scalars.first, first == " " || first == "\n" || first == "\t" {
            skipped += first == "\n" ? 1 : 0
            scalars = scalars.dropFirst()
        }
        let text = String(Substring(scalars)).replacingOccurrences(of: "\t", with: MarkdownRenderer.tabSpaces)
        return (text, skipped)
    }

    /// `text` from UTF-8 offset `offset`, which is a line's first byte.
    static func suffix(of text: String, from offset: Int) -> String {
        var text = text
        return text.withUTF8 { String(decoding: UnsafeBufferPointer(rebasing: $0[offset...]), as: UTF8.self) }
    }

    /// True when `text` starts with every byte of `prefix`.
    static func extends(_ text: String, _ prefix: String) -> Bool {
        var text = text
        var prefix = prefix
        return text.withUTF8 { bytes in
            prefix.withUTF8 { head in
                head.count <= bytes.count && (head.isEmpty || memcmp(bytes.baseAddress, head.baseAddress, head.count) == 0)
            }
        }
    }

    /// True when `text`, from UTF-8 offset `start` (a scalar's first byte), has nothing that
    /// breaks the line mapping: no C0 control but tab and line feed, no DEL, no C1 control
    /// (the escape introducers and NEL are among them), no U+2028 or U+2029.
    static func isPlain(_ text: String, from start: Int) -> Bool {
        var text = text
        return text.withUTF8 { bytes in
            bytes.indices[start...].allSatisfy { index in
                switch bytes[index] {
                case lineFeed, 0x09: true
                case ..<0x20, 0x7F: false
                case 0xC2: bytes[index + 1] >= 0xA0
                case 0xE2: !(bytes[index + 1] == 0x80 && (bytes[index + 2] == 0xA8 || bytes[index + 2] == 0xA9))
                default: true
                }
            }
        }
    }

    /// The UTF-8 offset in `tail` of its line number `line` (0 is the first), by line
    /// feeds; nil when `tail` has fewer lines.
    static func offset(ofLine line: Int, in tail: String) -> Int? {
        var tail = tail
        return tail.withUTF8 { bytes in
            var offset = 0
            for _ in 0..<line {
                guard let found = bytes[offset...].firstIndex(of: lineFeed) else { return nil }
                offset = found + 1
            }
            return offset
        }
    }
}

private extension MarkdownBlock {
    var isList: Bool {
        switch self {
        case .bulletList, .numberedList: true
        default: false
        }
    }

    var isTable: Bool {
        if case .table = self { return true }
        return false
    }
}

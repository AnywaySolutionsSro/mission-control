import Foundation

/// When a plan's rendered Markdown shows every character of its source: an allow-list.
///
/// A plan renders in full only when every line fits a small grammar the renderer draws
/// without hiding anything. Anything else (links, references, images, tables, HTML, entities,
/// escapes, emphasis in any but the plainest shape, fences with more than a language word,
/// non-ASCII spaces, long words, hidden characters) is not, and the card offers the verbatim
/// source ("Open full plan") instead. Nothing is ever proven safe by spotting a bad pattern.
///
/// The grammar, per line:
/// - blank, with ASCII spaces only for indentation;
/// - optional block markers: `> ` (repeatable), then `#`–`######` and a space, or a list marker
///   `- `, `* `, `+ ` or `N. ` (a number the renderer keeps: 1, or one more than the last at
///   that indentation);
/// - a code fence of three or more backticks or tildes whose parsed info string is empty or one
///   language word; the lines up to its closing fence are taken verbatim (an unclosed fence is
///   refused);
/// - inline: code spans (any content between matching backtick runs), `**word…**` and
///   `_word…_` with whitespace or the line's edge outside and a letter or digit inside, and
///   plain text: letters, digits, ASCII space and `plainPunctuation`;
/// - no word longer than `MarkdownRenderer.Limits.url`.
enum PlanGrammar {
    /// Punctuation the renderer draws as itself. Not `\ * _ ~ & < > [ ] | !` or a backtick.
    static let plainPunctuation: Set<Character> = [
        ".", ",", ";", ":", "'", "\"", "?", "(", ")", "-", "/", "+", "=", "%", "$", "#", "@", "^", "{", "}",
        "’", "‘", "“", "”", "–", "—", "…",
    ]
    static let longestWord = MarkdownRenderer.Limits.url

    /// True when every line of `plan` fits the grammar.
    static func rendersInFull(_ plan: String) -> Bool {
        var fence: MarkdownLine.Fence?
        var numbers = NumberTracker()
        for line in plan.split(separator: "\n", omittingEmptySubsequences: false) {
            if let open = fence {
                if open.closes(line) { fence = nil }
                continue
            }
            if let opening = MarkdownLine.fence(line) {
                guard opening.info.isEmpty || opening.language == opening.info else { return false }
                fence = opening
                continue
            }
            guard fits(line, numbers: &numbers) else { return false }
        }
        return fence == nil
    }

    /// One line outside a fence.
    static func fits(_ line: Substring, numbers: inout NumberTracker) -> Bool {
        let indent = line.prefix { $0 == " " }.count
        var rest = line.dropFirst(indent)
        guard !rest.isEmpty else { return true }
        while rest.hasPrefix("> ") { rest = rest.dropFirst(2) }
        guard let content = blockMarker(rest, indent: indent, numbers: &numbers) else { return false }
        return inline(content)
    }

    /// `rest` after a heading or list marker, if it starts with one; nil for a numbered item
    /// whose number the renderer would not show as written. Any other line ends the numbered
    /// lists at its indentation and deeper.
    static func blockMarker(_ rest: Substring, indent: Int, numbers: inout NumberTracker) -> Substring? {
        if let item = MarkdownLine.listItem(rest) {
            guard item.ordered else {
                numbers.end(at: indent)
                return item.content
            }
            // Only `N. text`: never `N)`, never a bare `N.`.
            let delimiter = rest.drop { $0.isASCII && $0.isNumber }.first
            guard delimiter == ".", !item.content.isEmpty, numbers.keeps(item.number, at: indent) else { return nil }
            return item.content
        }
        numbers.end(at: indent)
        let hashes = rest.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes) else { return rest }
        let content = rest.dropFirst(hashes)
        // A heading as the renderer reads it: no empty heading, no closing `#`s it would strip.
        guard content.first == " " else { return content.isEmpty ? nil : rest }
        guard let heading = MarkdownLine.heading(rest), !heading.text.isEmpty,
              heading.text == MarkdownLine.trimmed(content) else { return nil }
        return content.dropFirst()
    }

    /// Code spans, plain emphasis and plain text; no word over `longestWord`.
    static func inline(_ text: Substring) -> Bool {
        guard !text.split(separator: " ").contains(where: { $0.count > longestWord }) else { return false }
        var index = text.startIndex
        while index < text.endIndex {
            if isBacktick(text[index]) {
                guard let end = codeSpanEnd(text, from: index) else { return false }
                index = end
            } else if let end = emphasisEnd(text, from: index) {
                index = end
            } else {
                guard isPlain(text[index]) else { return false }
                index = text.index(after: index)
            }
        }
        return true
    }

    static func isPlain(_ character: Character) -> Bool {
        character == " " || character.isLetter || character.isNumber || plainPunctuation.contains(character)
    }

    /// The index after a code span opening at `start`: the matching run of as many backticks.
    /// Compared by scalars: Swift's `Character ==` is canonical equivalence, and U+1FEF (which
    /// decomposes to a backtick) would pass for one where the renderer sees none.
    static func codeSpanEnd(_ text: Substring, from start: Substring.Index) -> Substring.Index? {
        let run = text[start...].prefix(while: isBacktick)
        let body = text[run.endIndex...]
        var search = body.startIndex
        while let found = body[search...].firstIndex(where: isBacktick) {
            let closing = body[found...].prefix(while: isBacktick)
            if closing.count == run.count { return closing.endIndex }
            search = closing.endIndex
        }
        return nil
    }

    /// Exactly one U+0060, by scalars.
    static func isBacktick(_ character: Character) -> Bool {
        character.unicodeScalars.elementsEqual(["`"])
    }

    /// Whether `text` starts with `mark`, scalar for scalar.
    static func startsWith(_ text: Substring, _ mark: String) -> Bool {
        text.unicodeScalars.starts(with: mark.unicodeScalars)
    }

    /// The index after `**word…**` or `_word…_` opening at `start`, in its plainest shape:
    /// whitespace or the line's edge outside, a letter or digit inside, plain text between.
    static func emphasisEnd(_ text: Substring, from start: Substring.Index) -> Substring.Index? {
        guard let mark = ["**", "_"].first(where: { startsWith(text[start...], $0) }) else { return nil }
        guard start == text.startIndex || text[text.index(before: start)] == " " else { return nil }
        let body = text[text.index(start, offsetBy: mark.count)...]
        guard let first = body.first, first.isLetter || first.isNumber, let close = body.range(of: mark, options: .literal)
        else {
            return nil
        }
        let inner = body[..<close.lowerBound]
        guard let last = inner.last, last.isLetter || last.isNumber, inner.allSatisfy(isPlain) else { return nil }
        guard close.upperBound == text.endIndex || text[close.upperBound] == " " else { return nil }
        return close.upperBound
    }

    /// The last number of the numbered list open at each indentation. The renderer numbers a
    /// list on from its first item, so an item is shown as written only when it starts a list
    /// with 1 or follows the previous item at its indentation by one. A deeper indentation ends
    /// when a shallower one appears; no more lists are open at once than the renderer nests.
    struct NumberTracker {
        private var last: [Int: Int] = [:]

        mutating func keeps(_ number: Int, at indent: Int) -> Bool {
            last = last.filter { $0.key <= indent }
            let expected = last[indent].map { $0 + 1 } ?? 1
            guard number == expected else { return false }
            last[indent] = number
            return last.count <= MarkdownRenderer.Limits.listDepth
        }

        /// A line that is not a numbered item ends the lists at `indent` and deeper.
        mutating func end(at indent: Int) {
            last = last.filter { $0.key < indent }
        }
    }
}

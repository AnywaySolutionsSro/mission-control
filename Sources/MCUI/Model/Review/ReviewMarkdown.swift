import Foundation

/// A small, safe Markdown renderer for the file viewer: block structure by line (headings,
/// lists, quotes, fenced code, rules, paragraphs) and inline emphasis and code through
/// Foundation's inline-only parser. Links and images lose their targets, so nothing is
/// fetched or opened; the input is already-sanitized viewer lines.
enum ReviewMarkdown {
    static func blocks(_ lines: [String]) -> [MarkdownBlock] {
        var parser = Parser()
        for line in lines {
            parser.take(line)
        }
        return parser.finish()
    }

    /// Inline Markdown as attributed text without links or images; plain text if it does not parse.
    static func inline(_ text: String) -> AttributedString {
        inline(text, parse: parse)
    }

    static func inline(_ text: String, parse: (String) throws -> AttributedString) -> AttributedString {
        var attributed = (try? parse(text)) ?? AttributedString(text)
        for run in attributed.runs {
            attributed[run.range].link = nil
            attributed[run.range].imageURL = nil
        }
        return attributed
    }

    static func parse(_ text: String) throws -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        return try AttributedString(markdown: text, options: options)
    }

    private struct Parser {
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var bullets: [String] = []
        var numbered: (start: Int, items: [String])?
        var quote: [String] = []
        var code: (language: String?, lines: [String])?

        mutating func take(_ line: String) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if var open = code {
                if trimmed.hasPrefix("```") {
                    blocks.append(.code(language: open.language, text: open.lines.joined(separator: "\n")))
                    code = nil
                } else {
                    open.lines.append(line)
                    code = open
                }
                return
            }
            if trimmed.hasPrefix("```") {
                flush()
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                code = (language.isEmpty ? nil : language, [])
            } else if trimmed.isEmpty {
                flush()
            } else if let heading = Self.heading(trimmed) {
                flush()
                blocks.append(.heading(level: heading.level, ReviewMarkdown.inline(heading.text)))
            } else if ["---", "***", "___"].contains(trimmed) {
                flush()
                blocks.append(.rule)
            } else if let item = Self.bullet(trimmed) {
                flush(keepingBullets: true)
                bullets.append(item)
            } else if let item = Self.numberedItem(trimmed) {
                flush(keepingNumbered: true)
                numbered = (numbered?.start ?? item.number, (numbered?.items ?? []) + [item.text])
            } else if trimmed.hasPrefix(">") {
                flush(keepingQuote: true)
                quote.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
            } else {
                flush(keepingParagraph: true)
                paragraph.append(trimmed)
            }
        }

        mutating func flush(
            keepingBullets: Bool = false, keepingNumbered: Bool = false, keepingQuote: Bool = false,
            keepingParagraph: Bool = false
        ) {
            if !keepingParagraph, !paragraph.isEmpty {
                blocks.append(.paragraph(ReviewMarkdown.inline(paragraph.joined(separator: " "))))
                paragraph = []
            }
            if !keepingBullets, !bullets.isEmpty {
                blocks.append(.bulletList(bullets.map(ReviewMarkdown.inline)))
                bullets = []
            }
            if !keepingNumbered, let list = numbered {
                blocks.append(.numberedList(start: list.start, list.items.map(ReviewMarkdown.inline)))
                numbered = nil
            }
            if !keepingQuote, !quote.isEmpty {
                blocks.append(.quote(ReviewMarkdown.inline(quote.joined(separator: " "))))
                quote = []
            }
        }

        mutating func finish() -> [MarkdownBlock] {
            if let open = code {
                blocks.append(.code(language: open.language, text: open.lines.joined(separator: "\n")))
                code = nil
            }
            flush()
            return blocks
        }

        static func heading(_ line: String) -> (level: Int, text: String)? {
            let hashes = line.prefix { $0 == "#" }.count
            guard (1...6).contains(hashes), line.dropFirst(hashes).first == " " else { return nil }
            return (hashes, String(line.dropFirst(hashes + 1)))
        }

        static func bullet(_ line: String) -> String? {
            guard let first = line.first, "-*+".contains(first), line.dropFirst().first == " " else { return nil }
            return String(line.dropFirst(2))
        }

        static func numberedItem(_ line: String) -> (number: Int, text: String)? {
            let digits = line.prefix(while: \.isASCIIDigit)
            guard (1...9).contains(digits.count), let number = Int(digits),
                  line.dropFirst(digits.count).hasPrefix(". ") else { return nil }
            return (number, String(line.dropFirst(digits.count + 2)))
        }
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

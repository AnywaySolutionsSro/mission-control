import Foundation
import MCProtocol

/// The supervisor's text is written by a model that read untrusted repository content, so
/// it is made inert before it is shown: escape sequences and hidden scalars dropped, every
/// line sanitized on its own (line breaks and indentation kept), runs of blank lines
/// collapsed, and the whole bounded. Where it is then drawn as Markdown (`ProjectMarkdown`),
/// every link is taken off (`MarkdownBlock.withoutLinks`) and images become text: nothing is
/// ever clickable, fetched or run.
enum SupervisorText {
    /// Display limits, in Characters.
    enum Limits {
        static let title = 120
        static let rationale = 1_200
        static let prompt = 4_096
        static let summary = 8_000
        static let message = 4_000
        static let reason = 160
        static let lines = 240
        static let indent = 12
    }

    /// Scalars read per allowed output Character, so a huge payload is never scanned in full.
    private static let scanFactor = 5

    /// Multi-line text, each line sanitized; `maxLength` bounds the whole result, which ends
    /// in `…` when anything was cut.
    static func multiline(_ s: String, maxLength: Int) -> String {
        multilineResult(s, maxLength: maxLength).text
    }

    /// `multiline`, with whether a sanitizer limit changed any line (`SanitizedText.capped`),
    /// from the same pass that made the text. A capped text is shown but never sent.
    static func multilineResult(_ s: String, maxLength: Int) -> (text: String, capped: Bool) {
        let bounded = String(s.unicodeScalars.prefix(maxLength * scanFactor))
        var budget = maxLength
        var lines: [String] = []
        var capped = false
        var cut = bounded.unicodeScalars.count < s.unicodeScalars.count
        for raw in bounded.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            guard budget > 0, lines.count < Limits.lines else {
                cut = true
                break
            }
            let result = plainLine(String(raw), maxLength: budget)
            let text = result.text
            capped = capped || result.capped
            if text.isEmpty, lines.last?.isEmpty ?? true {
                continue
            }
            let line = text.isEmpty ? "" : indentation(of: raw) + text
            lines.append(line)
            budget -= line.count + 1
        }
        while lines.last?.isEmpty == true {
            lines.removeLast()
        }
        let text = lines.joined(separator: "\n")
        return (cut && !text.hasSuffix("…") ? text + "…" : text, capped)
    }

    /// One line as `CardText.plain` makes it (the same bounded prefix), with its flag.
    private static func plainLine(_ s: String, maxLength: Int) -> SanitizedText {
        let scalars = s.unicodeScalars
        let limit = maxLength * scanFactor
        let input = scalars.count > limit ? String(scalars.prefix(limit)) : s
        return TextSanitizer.plainResult(input, maxLength: maxLength)
    }

    /// A line's leading spaces (a tab counts four), capped, so lists and code keep their shape.
    static func indentation(of line: Substring) -> String {
        var width = 0
        for character in line {
            if character == " " {
                width += 1
            } else if character == "\t" {
                width += 4
            } else {
                break
            }
        }
        return String(repeating: " ", count: min(width, Limits.indent))
    }

    /// One line of untrusted text.
    static func line(_ s: String, maxLength: Int) -> String {
        CardText.plain(s, maxLength: maxLength)
    }

    /// A whole-dollar amount, `$162`. Anything not a finite, non-negative number reads `$0`.
    static func dollars(_ value: Double) -> String {
        let clamped = value.isFinite ? min(max(value, 0), 1_000_000) : 0
        return "$\(Int(clamped.rounded()))"
    }

    /// The first seven characters of a git sha, sanitized.
    static func shortSha(_ sha: String) -> String {
        String(CardText.plain(sha, maxLength: 40).prefix(7))
    }
}

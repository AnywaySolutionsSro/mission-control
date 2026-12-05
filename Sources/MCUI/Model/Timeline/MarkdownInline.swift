import Foundation
import MCProtocol
import SwiftUI

/// The marker drawn before a list item, carried on the item's text by the renderer:
/// nested items are indented by `depth` and show `◦` or their own number.
public struct MarkdownListMarker: Hashable, Sendable {
    public let depth: Int
    public let label: String

    public init(depth: Int, label: String) {
        self.depth = depth
        self.label = label
    }
}

enum MarkdownListMarkerKey: AttributedStringKey {
    typealias Value = MarkdownListMarker
    static let name = "MissionControl.MarkdownListMarker"
}

/// Inline Markdown for one block, made inert.
///
/// Parsed with `.inlineOnlyPreservingWhitespace` and no extended attributes, then rebuilt
/// run by run from plain text, so only what is set here survives: bold, italic, inline
/// code and strikethrough, plus colours. Links are accent-coloured and underlined, followed
/// by the URL in brackets when the text differs from it, so `[docs.apple.com](javascript:…)`
/// shows where it really points. Only web links (`http`/`https` with a host) stay
/// clickable, opening in the browser of the Mac in use; every other scheme (`javascript:`,
/// `file:`, `data:`, app schemes) loses its `.link`. Bare web URLs (the parser links them) are clickable too. Images become `[image: alt]` (nothing is ever fetched), raw
/// HTML stays literal text, and each run is sanitized again because character
/// references (`&#x202E;`) are decoded by the parser.
enum MarkdownInline {
    typealias Parser = (String) throws -> AttributedString

    static let options = AttributedString.MarkdownParsingOptions(
        allowsExtendedAttributes: false,
        interpretedSyntax: .inlineOnlyPreservingWhitespace,
        failurePolicy: .returnPartiallyParsedIfPossible
    )
    static let keptIntents: InlinePresentationIntent = [.emphasized, .stronglyEmphasized, .code, .strikethrough]
    static let objectReplacement: Character = "\u{FFFC}"

    static func parse(_ text: String) throws -> AttributedString {
        try AttributedString(markdown: text, options: options)
    }

    static func render(_ text: String, parser: Parser = parse) -> AttributedString {
        let bounded = bound(text, to: MarkdownRenderer.Limits.inline)
        guard let parsed = try? parser(bounded) else { return AttributedString(bounded) }
        var output = AttributedString()
        for (link, range) in parsed.runs[\.link] {
            var piece = AttributedString()
            for run in parsed[range].runs {
                let text = String(parsed[run.range].characters)
                piece += styled(text, image: run.imageURL != nil, intent: run.inlinePresentationIntent)
            }
            output += link.map { linked(piece, to: $0) } ?? piece
        }
        return output
    }

    /// The characters that can start inline Markdown, an entity, an autolink or an escape.
    static let markupCharacters: Set<Character> = ["*", "_", "`", "[", "]", "<", ">", "&", "\\", "!", "~", ":", "@"]

    /// `render` for a table cell: a cell with none of `markupCharacters` and no `www.` (the
    /// parser links it), as most cells, is only sanitized, which is what `render` makes of
    /// it, without the parser's cost.
    static func renderCell(_ text: String) -> AttributedString {
        guard text.contains(where: markupCharacters.contains) || text.range(of: "www.", options: .caseInsensitive) != nil else {
            return AttributedString(sanitizeRun(text))
        }
        return render(text)
    }

    /// A muted line such as the truncation notice.
    static func muted(_ text: String) -> AttributedString {
        var output = AttributedString(text)
        output.foregroundColor = Palette.textTertiary
        return output
    }

    static func bound(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit - 1)) + "…"
    }

    private static func styled(_ raw: String, image: Bool, intent: InlinePresentationIntent?) -> AttributedString {
        let text = sanitizeRun(raw)
        if image { return muted(imageLabel(text)) }
        var run = AttributedString(text)
        let kept = (intent ?? []).intersection(keptIntents)
        if !kept.isEmpty { run.inlinePresentationIntent = kept }
        if kept.contains(.code) { run.backgroundColor = Palette.neutralSoft }
        return run
    }

    /// `TextSanitizer.multiline` for one run, keeping the spaces at its ends (it trims
    /// them, and runs meet at spaces): the run is sanitized between two sentinels.
    static func sanitizeRun(_ raw: String) -> String {
        let sentinel: Unicode.Scalar = "x"
        let bytes = MarkdownRenderer.Limits.inline * 4
        var scalars = TextSanitizer.multiline("\(sentinel)\(raw)\(sentinel)", maxBytes: bytes).unicodeScalars.dropFirst()
        if scalars.last == sentinel { scalars = scalars.dropLast() }
        return String(String.UnicodeScalarView(scalars))
    }

    static func imageLabel(_ alt: String) -> String {
        let trimmed = alt.filter { $0 != objectReplacement }.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "[image]" : "[image: \(trimmed)]"
    }

    /// A web URL the user may open: `http`/`https` with a host, nothing else.
    static func openable(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    private static func linked(_ piece: AttributedString, to url: URL) -> AttributedString {
        var text = piece
        text.foregroundColor = Palette.accent
        text.underlineStyle = .single
        text.link = openable(url)
        let shown = urlLabel(url)
        guard !matches(String(piece.characters), shown) else { return text }
        return text + muted(" [\(shown)]")
    }

    static func urlLabel(_ url: URL) -> String {
        TextSanitizer.plain(url.absoluteString, maxLength: MarkdownRenderer.Limits.url)
    }

    /// True when the link text already says exactly where it goes.
    static func matches(_ text: String, _ shown: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == shown || "mailto:" + trimmed == shown
    }
}

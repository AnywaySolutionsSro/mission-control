import Foundation
import MCProtocol

/// The plan an agent asks to have approved (`ExitPlanMode`, `DecisionRecord.plan`), ready
/// for its card: rendered through the conversation's Markdown renderer with every link made
/// inert (the plan is the agent's text; nothing in it is opened from an approval), and its
/// source revealed line by line for the opened well.
///
/// Approve needs the user to have seen all of it. `rendersInFull` says when the rendered
/// plan is the whole plan: small enough that the renderer cuts nothing, no hidden characters,
/// and none of the Markdown it draws with less than the source holds (`isLossy`): links,
/// reference definitions, images, tables, fence info beyond one language word, over-long words.
/// Any other plan offers "Open full plan" first, and a plan whose source is cut even there
/// is never approved (`sourceFits`).
public struct PlanCardModel: Equatable, Sendable {
    public enum Limits {
        public static let renderedBytes = 16_384
        public static let renderedLines = 200
        public static let renderedLine = 2_000
    }

    public let blocks: [MarkdownBlock]
    public let source: RevealedText
    public let rendersInFull: Bool

    public init(_ plan: String, cache: MarkdownCache = MarkdownRenderer.cache) {
        blocks = cache.blocks(for: plan).map(Self.inert)
        source = CardText.revealLines(plan, maxLength: AppModel.Limits.fullDetail)
        rendersInFull = Self.rendersInFull(plan)
    }

    /// True when the rendered plan shows every character of `plan`.
    static func rendersInFull(_ plan: String) -> Bool {
        guard plan.utf8.count <= Limits.renderedBytes else { return false }
        let lines = plan.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count <= Limits.renderedLines else { return false }
        let fits = lines.allSatisfy { line in line.count <= Limits.renderedLine && !Self.isLossy(line) }
        return fits && !CardText.revealLines(plan, maxLength: AppModel.Limits.fullDetail).hadHiddenCharacters
    }

    /// Markdown that the renderer draws with less than the source holds: links and their
    /// titles or destinations (`](`), reference definitions (`]:`, `][`), images (`![`) and
    /// tables (any `|`: the renderer reads them without outer pipes too, and cuts cells).
    static let lossyMarks = ["](", "]:", "][", "![", "|"]

    /// A line the renderer may draw with less than it holds: one of `lossyMarks`, a code
    /// fence whose info string is more than one language word (only the word is drawn), or a
    /// word longer than the renderer shows of a URL (`MarkdownRenderer.Limits.url`).
    static func isLossy(_ line: Substring) -> Bool {
        guard !lossyMarks.contains(where: { line.contains($0) }) else { return true }
        if MarkdownLine.fence(line) != nil {
            let info = MarkdownLine.trimmed(line.drop { $0 == " " || $0 == "`" || $0 == "~" })
            guard info.isEmpty || MarkdownLine.language(info) == info else { return true }
        }
        return line.split(whereSeparator: \.isWhitespace).contains { $0.count > MarkdownRenderer.Limits.url }
    }

    /// True when the opened well shows the whole source: otherwise the plan is deny-only.
    static func sourceFits(_ plan: String) -> Bool {
        !CardText.revealLines(plan, maxLength: AppModel.Limits.fullDetail).truncated
    }

    /// The same block with no link left in it: link text keeps its colour and the URL shown
    /// after it, but nothing can be clicked.
    static func inert(_ block: MarkdownBlock) -> MarkdownBlock {
        switch block {
        case .paragraph(let text): .paragraph(inert(text))
        case .heading(let level, let text): .heading(level: level, inert(text))
        case .bulletList(let items): .bulletList(items.map(inert))
        case .numberedList(let start, let items): .numberedList(start: start, items.map(inert))
        case .quote(let text): .quote(inert(text))
        case .code, .rule: block
        }
    }

    static func inert(_ text: AttributedString) -> AttributedString {
        var output = AttributedString()
        for (link, range) in text.runs[\.link] {
            var piece = AttributedString(text[range])
            if link != nil {
                piece.link = nil
                piece.underlineStyle = nil
            }
            output += piece
        }
        return output
    }
}

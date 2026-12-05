import Foundation
import MCProtocol

/// The plan an agent asks to have approved (`ExitPlanMode`, `DecisionRecord.plan`), ready
/// for its card: rendered through the conversation's Markdown renderer with every link made
/// inert (the plan is the agent's text; nothing in it is opened from an approval), and its
/// source revealed line by line for the opened well.
///
/// Approve needs the user to have seen all of it. `rendersInFull` says when the rendered
/// plan is the whole plan: small enough that the renderer cuts nothing, no hidden characters,
/// and every line in the allow-listed grammar of `PlanGrammar`.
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

    /// Answers of `rendersInFull`, so each plan is rendered and checked once.
    static let fidelity = PlanFidelityCache()

    /// True when the rendered plan shows every character of `plan`. Cheap filters first:
    /// within the sizes the renderer never cuts, no whitespace but ASCII spaces and line
    /// breaks, no hidden character (`reveal`), no Character mixing an ASCII mark with other
    /// scalars (`fusesASCII`), no scalar that decomposes to ASCII (`decomposesToASCII`), and
    /// every line in the grammar (`PlanGrammar`). Then the real
    /// renderer is the authority: what it draws must show every scalar the source holds
    /// (`PlanFidelity.showsAll`).
    static func rendersInFull(_ plan: String, cache: MarkdownCache = MarkdownRenderer.cache) -> Bool {
        fidelity.answer(for: plan) {
            passesFilters(plan) && PlanFidelity.showsAll(plan, blocks: cache.blocks(for: plan))
        }
    }

    static func passesFilters(_ plan: String) -> Bool {
        guard plan.utf8.count <= Limits.renderedBytes else { return false }
        let lines = plan.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count <= Limits.renderedLines, lines.allSatisfy({ $0.count <= Limits.renderedLine }) else {
            return false
        }
        // Only ASCII spaces and line breaks: the renderer reads any other space as one, so the
        // grammar below sees exactly the lines it parses.
        let otherSpace = plan.unicodeScalars.contains { $0.properties.isWhitespace && $0 != " " && $0 != "\n" }
        return !otherSpace && !plan.contains(where: fusesASCII) && !plan.unicodeScalars.contains(where: decomposesToASCII)
            && !CardText.revealLines(plan, maxLength: AppModel.Limits.fullDetail).hadHiddenCharacters
            && PlanGrammar.rendersInFull(plan)
    }

    /// A non-ASCII scalar that canonically stands for ASCII syntax: its decomposition is one
    /// ASCII scalar (U+1FEF a backtick, U+037E a semicolon, U+212A a K) or holds ASCII
    /// punctuation (U+226E `<` with a stroke, U+2260 `=` with one). Swift compares Characters by
    /// canonical equivalence and Foundation does not, so such a scalar could pass for Markdown
    /// syntax on one side and not the other. An accented letter (`é`: `e` and a mark) is fine.
    static func decomposesToASCII(_ scalar: Unicode.Scalar) -> Bool {
        guard !scalar.isASCII else { return false }
        let parts = Array(String(scalar).decomposedStringWithCanonicalMapping.unicodeScalars)
        if parts.count == 1, parts[0].isASCII { return true }
        return parts.contains { $0.isASCII && !$0.properties.isAlphabetic && !("0"..."9").contains($0) }
    }

    /// A Character of several scalars that holds an ASCII scalar anywhere but as a leading
    /// letter or digit: a prepended letter or a combining mark fused with `[`, `` ` ``, `\`,
    /// `&`… would hide Markdown syntax inside a "letter" from the grammar.
    static func fusesASCII(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        guard scalars.count > 1 else { return false }
        return scalars.enumerated().contains { offset, scalar in
            scalar.isASCII && (offset > 0 || !(scalar.properties.isAlphabetic || ("0"..."9").contains(scalar)))
        }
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
        case .table(let table): .table(table.mapText(inert))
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

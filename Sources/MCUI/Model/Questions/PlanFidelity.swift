import CryptoKit
import Foundation
import Synchronization

/// The authority on whether the plan card shows a plan whole: render it with the real
/// renderer, then check that every non-whitespace scalar of the source that is not markup
/// appears in what is drawn, in order, and that every numbered item keeps its number.
///
/// "Markup" is only what the plan grammar admits as such: block markers (`> `, `# `, `- `,
/// `* `, `+ `), fence lines, code-span backticks and plain `**`/`_` delimiters. A numbered
/// item's `N.` is not markup: it must be drawn as written. What is drawn is each block's
/// visible text: list marker labels, inline characters, and a code block's language and
/// text. Anything the renderer drops, cuts, renumbers or rewrites shows up as a miss.
enum PlanFidelity {
    /// True when `blocks` (the renderer's output for `plan`) show all of it.
    static func showsAll(_ plan: String, blocks: [MarkdownBlock]) -> Bool {
        misses(plan, shown: visible(blocks)).isEmpty && orderedLabels(blocks) == sourceLabels(plan)
    }

    /// Where `shown` and `expected(plan)` part, walked together scalar by scalar (whitespace
    /// aside): every shown scalar that is not the next expected one, then every expected one
    /// never reached. Exact, so a stray scalar in what is drawn can never stand in for a
    /// missing one further on.
    static func misses(_ plan: String, shown: String) -> [Unicode.Scalar] {
        let want = expected(plan)
        var next = 0
        var missed: [Unicode.Scalar] = []
        for scalar in shown.unicodeScalars where !scalar.properties.isWhitespace {
            if next < want.count, scalar == want[next] {
                next += 1
            } else {
                missed.append(scalar)
            }
        }
        return missed + want[next...]
    }

    /// What the reader sees of `blocks` that stands for the source, one line per block or item:
    /// numbered items' labels (a bullet's mark stands for nothing), the text without its muted
    /// runs (a link's address, `[image: …]`, the truncation notice, all the renderer's own), and
    /// a code block's language and text.
    static func visible(_ blocks: [MarkdownBlock]) -> String {
        var out = ""
        for block in blocks {
            switch block {
            case .paragraph(let text), .quote(let text), .heading(_, let text):
                out += unmuted(text) + "\n"
            case .bulletList(let items), .numberedList(_, let items):
                for item in items {
                    let label = numberLabel(item) ?? ""
                    out += label + " " + unmuted(item) + "\n"
                }
            case .code(let language, let text):
                out += (language ?? "") + "\n" + text + "\n"
            case .rule:
                out += "\n"
            case .table(let table):
                for row in [table.header] + table.rows {
                    out += row.map(\.plain).joined(separator: " ") + "\n"
                }
            }
        }
        return out
    }

    /// The labels of every numbered item drawn, in order, from lists of either kind (a
    /// numbered list may nest in a bulleted one, and the other way round).
    static func orderedLabels(_ blocks: [MarkdownBlock]) -> [String] {
        blocks.flatMap { block -> [String] in
            switch block {
            case .bulletList(let items), .numberedList(_, let items): items.compactMap(numberLabel)
            default: []
            }
        }
    }

    /// An item's `N.` label; nil for a bullet.
    static func numberLabel(_ item: AttributedString) -> String? {
        guard let label = item.runs.first?[MarkdownListMarkerKey.self]?.label, label.hasSuffix(".") else { return nil }
        return label
    }

    /// The text of the runs the renderer did not mute (its own additions are muted).
    static func unmuted(_ text: AttributedString) -> String {
        text.runs.reduce(into: "") { out, run in
            guard run.foregroundColor != Palette.textTertiary else { return }
            out += String(text[run.range].characters)
        }
    }

    /// `N.` for every numbered item of the source outside fences and quotes, in order.
    static func sourceLabels(_ plan: String) -> [String] {
        var labels: [String] = []
        var fence: MarkdownLine.Fence?
        for line in plan.split(separator: "\n", omittingEmptySubsequences: false) {
            if let open = fence {
                if open.closes(line) { fence = nil }
                continue
            }
            if let opening = MarkdownLine.fence(line) {
                fence = opening
                continue
            }
            if let item = MarkdownLine.listItem(line), item.ordered { labels.append("\(item.number).") }
        }
        return labels
    }

    /// The non-whitespace scalars a reader must see: the source without the grammar's markup.
    static func expected(_ plan: String) -> [Unicode.Scalar] {
        var out = ""
        var fence: (mark: Character, length: Int)?
        let trimmedPlan = plan.trimmingCharacters(in: .whitespacesAndNewlines)
        for line in trimmedPlan.split(separator: "\n", omittingEmptySubsequences: false) {
            var rest = line.drop { $0 == " " }
            while rest.last == " " { rest = rest.dropLast() }
            if let open = fence {
                let run = rest.prefix { $0 == open.mark }.count
                if run >= open.length, rest.dropFirst(run).allSatisfy({ $0 == " " }) { fence = nil } else { out += rest }
                continue
            }
            if rest == "-" || rest == "+" || rest == "*" { continue }
            if let mark = rest.first, PlanGrammar.isBacktick(mark) || mark.unicodeScalars.elementsEqual(["~"]) {
                let run = rest.prefix { $0.unicodeScalars.elementsEqual(mark.unicodeScalars) }.count
                let info = rest.dropFirst(run)
                if run >= 3, !PlanGrammar.isBacktick(mark) || !info.contains(where: PlanGrammar.isBacktick) {
                    fence = (mark, run)
                    out += info
                    continue
                }
            }
            if isRule(line, rest) { continue }
            out += inlineText(blockContent(rest))
        }
        return out.unicodeScalars.filter { !$0.properties.isWhitespace }
    }

    private static func isRule(_ line: Substring, _ rest: Substring) -> Bool {
        let marks = rest.filter { $0 != " " }
        return line.prefix { $0 == " " }.count <= MarkdownLine.maxIndent && marks.count >= 3 && marks.allSatisfy { $0 == "-" }
    }

    /// The line without its quote, heading and bullet markers (a numbered item keeps `N.`).
    private static func blockContent(_ line: Substring) -> Substring {
        var rest = line
        while rest.hasPrefix("> ") { rest = rest.dropFirst(2) }
        let hashes = rest.prefix { $0 == "#" }.count
        if (1...6).contains(hashes), rest.dropFirst(hashes).first == " " { return rest.dropFirst(hashes + 1) }
        if rest.hasPrefix("- ") || rest.hasPrefix("* ") || rest.hasPrefix("+ ") { return rest.dropFirst(2) }
        return rest
    }

    /// The line without code-span backticks and plain `**`/`_` delimiters.
    private static func inlineText(_ rest: Substring) -> String {
        var out = ""
        var index = rest.startIndex
        while index < rest.endIndex {
            if PlanGrammar.isBacktick(rest[index]), let span = PlanGrammar.codeSpanEnd(rest, from: index) {
                let run = rest[index...].prefix(while: PlanGrammar.isBacktick)
                out += rest[run.endIndex..<rest.index(span, offsetBy: -run.count)]
                index = span
                continue
            }
            if let mark = ["**", "_"].first(where: { PlanGrammar.startsWith(rest[index...], $0) }),
               index == rest.startIndex || rest[rest.index(before: index)] == " " {
                let body = rest[rest.index(index, offsetBy: mark.count)...]
                if let close = body.range(of: mark, options: .literal), close.upperBound == rest.endIndex || rest[close.upperBound] == " " {
                    out += body[..<close.lowerBound]
                    index = close.upperBound
                    continue
                }
            }
            out.append(rest[index])
            index = rest.index(after: index)
        }
        return out
    }
}

/// Remembered answers of `PlanCardModel.rendersInFull`, by the SHA-256 of the plan's UTF-8
/// bytes (as `MarkdownCache` keys): never by `String`, whose `==` treats canonically equivalent
/// texts (a backtick and U+1FEF, NFC and NFD) as one. The card asks on every draw, and a plan is
/// rendered and checked once. Bounded; the oldest answer goes first.
final class PlanFidelityCache: Sendable {
    private struct State {
        var answers: [SHA256.Digest: Bool] = [:]
        var order: [SHA256.Digest] = []
    }

    let capacity: Int
    private let state = Mutex(State())

    init(capacity: Int = 32) {
        self.capacity = capacity
    }

    func answer(for plan: String, compute: () -> Bool) -> Bool {
        let key = SHA256.hash(data: Data(plan.utf8))
        if let known = state.withLock({ $0.answers[key] }) { return known }
        let answer = compute()
        state.withLock { state in
            guard state.answers.updateValue(answer, forKey: key) == nil else { return }
            state.order.append(key)
            if state.order.count > capacity { state.answers[state.order.removeFirst()] = nil }
        }
        return answer
    }

    var count: Int {
        state.withLock { $0.answers.count }
    }
}

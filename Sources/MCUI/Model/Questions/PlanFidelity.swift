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

    /// The scalars of `expected(plan)` not found, in order, in `shown`.
    static func misses(_ plan: String, shown: String) -> [Unicode.Scalar] {
        let hay = Array(shown.unicodeScalars.filter { !$0.properties.isWhitespace })
        var cursor = 0
        var missed: [Unicode.Scalar] = []
        for scalar in expected(plan) {
            if let at = hay[cursor...].firstIndex(of: scalar) {
                cursor = at + 1
            } else {
                missed.append(scalar)
            }
        }
        return missed
    }

    /// What the reader sees of `blocks`, one line per block or item.
    static func visible(_ blocks: [MarkdownBlock]) -> String {
        var out = ""
        for block in blocks {
            switch block {
            case .paragraph(let text), .quote(let text), .heading(_, let text):
                out += String(text.characters) + "\n"
            case .bulletList(let items), .numberedList(_, let items):
                for item in items {
                    let label = item.runs.first?[MarkdownListMarkerKey.self]?.label ?? ""
                    out += label + " " + String(item.characters) + "\n"
                }
            case .code(let language, let text):
                out += (language ?? "") + "\n" + text + "\n"
            case .rule:
                out += "\n"
            }
        }
        return out
    }

    /// The labels of every numbered item drawn, in order.
    static func orderedLabels(_ blocks: [MarkdownBlock]) -> [String] {
        blocks.flatMap { block -> [String] in
            guard case .numberedList(_, let items) = block else { return [] }
            return items.compactMap { $0.runs.first?[MarkdownListMarkerKey.self]?.label }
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
            if let mark = rest.first, mark == "`" || mark == "~" {
                let run = rest.prefix { $0 == mark }.count
                let info = rest.dropFirst(run)
                if run >= 3, mark == "~" || !info.contains("`") {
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
            if rest[index] == "`", let span = PlanGrammar.codeSpanEnd(rest, from: index) {
                let run = rest[index...].prefix { $0 == "`" }
                out += rest[run.endIndex..<rest.index(span, offsetBy: -run.count)]
                index = span
                continue
            }
            if let mark = ["**", "_"].first(where: { rest[index...].hasPrefix($0) }),
               index == rest.startIndex || rest[rest.index(before: index)] == " " {
                let body = rest[rest.index(index, offsetBy: mark.count)...]
                if let close = body.range(of: mark), close.upperBound == rest.endIndex || rest[close.upperBound] == " " {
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

/// Remembered answers of `PlanCardModel.rendersInFull`, by plan text: the card asks on every
/// draw, and a plan is rendered and checked once. Bounded; the oldest answer goes first.
final class PlanFidelityCache: Sendable {
    private struct State {
        var answers: [String: Bool] = [:]
        var order: [String] = []
    }

    let capacity: Int
    private let state = Mutex(State())

    init(capacity: Int = 32) {
        self.capacity = capacity
    }

    func answer(for plan: String, compute: () -> Bool) -> Bool {
        if let known = state.withLock({ $0.answers[plan] }) { return known }
        let answer = compute()
        state.withLock { state in
            guard state.answers.updateValue(answer, forKey: plan) == nil else { return }
            state.order.append(plan)
            if state.order.count > capacity { state.answers[state.order.removeFirst()] = nil }
        }
        return answer
    }

    var count: Int {
        state.withLock { $0.answers.count }
    }
}

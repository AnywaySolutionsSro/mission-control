import Foundation
import Testing
@testable import MCUI

/// U4 round 4: thousands of seeded plans; any plan the card admits as shown in full must show
/// every scalar a reader is owed, judged by an oracle written apart from `PlanFidelity` (the
/// review's probe: its own visible text and its own expected scalars).
struct PlanFidelityFuzzTests {
    struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    static let indents = ["", "", "", " ", "  ", "   ", "    ", "      "]
    static let markers = [
        "", "", "", "", "> ", "> > ", ">", "# ", "## ", "#", "##", "###### ", "####### ", "- ", "* ", "+ ", "-", "+",
        "1. ", "2. ", "3. ", "1) ", "2) ", "7.", "1.", "10. ", "1.  ", "```", "```swift", "~~~", "~~~~", "``` a b", "~~~ a",
        "---", "- - -", "===", "0. ", "01. ",
    ]
    static let tokens = [
        "a", "b2", "foo", "Zeta", " ", " ", "  ", ".", ",", ";", ":", "'", "\"", "?", "(", ")", "-", "/", "+", "=", "%", "$",
        "#", "@", "^", "{", "}", "’", "“", "–", "…", "`", "`", "``", "```", "**", "**", "_", "_", "*", "__", "***", "\\", "<",
        ">", "&", "[", "]", "|", "!", "~", "http://x.y/z", "https://example.com/a(b)", " #", " ##", "&amp;", "<b>", "é", "١",
        "e\u{301}", "`\u{301}", "\u{0D4E}[", "\u{0D4E}&", "--", "1.", "1)", "#12", "->", "e.g.", "file:///etc",
    ]

    static func plan(_ rng: inout SeededGenerator) -> String {
        var lines: [String] = []
        for _ in 0..<Int.random(in: 1...6, using: &rng) {
            if Int.random(in: 0..<10, using: &rng) == 0 {
                lines.append("")
                continue
            }
            var line = indents.randomElement(using: &rng)! + markers.randomElement(using: &rng)!
            if Int.random(in: 0..<6, using: &rng) == 0 { line += markers.randomElement(using: &rng)! }
            for _ in 0..<Int.random(in: 0...6, using: &rng) { line += tokens.randomElement(using: &rng)! }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    @Test(arguments: [1, 2, 3])
    func admittedPlansShowEverything(seed: UInt64) {
        var rng = SeededGenerator(state: seed)
        var admitted = 0
        for _ in 0..<3_000 {
            let plan = Self.plan(&rng)
            guard PlanCardModel.rendersInFull(plan) else { continue }
            admitted += 1
            let missed = Oracle.misses(plan, shown: Oracle.visible(MarkdownRenderer.render(plan)))
            #expect(missed.isEmpty, "\(plan.debugDescription) misses \(missed)")
        }
        // The generator also produces plans the card does admit.
        #expect(admitted > 100)
    }
}

/// The probe's oracle, kept apart from the code it judges.
enum Oracle {
    static func visible(_ blocks: [MarkdownBlock]) -> String {
        var out = ""
        for block in blocks {
            switch block {
            case .paragraph(let text), .quote(let text), .heading(_, let text): out += String(text.characters) + "\n"
            case .bulletList(let items), .numberedList(_, let items):
                for item in items {
                    out += (item.runs.first?[MarkdownListMarkerKey.self]?.label ?? "?") + " " + String(item.characters) + "\n"
                }
            case .code(let language, let text): out += (language ?? "text") + "\n" + text + "\n"
            case .rule: out += "\n"
            case .table(let table): out += ([table.header] + table.rows).map { $0.map(\.plain).joined(separator: " ") + "\n" }.joined()
            }
        }
        return out
    }

    static func misses(_ plan: String, shown: String) -> [Unicode.Scalar] {
        let hay = Array(shown.unicodeScalars.filter { !$0.properties.isWhitespace })
        var cursor = 0
        var missed: [Unicode.Scalar] = []
        for scalar in expected(plan) {
            if let at = hay[cursor...].firstIndex(of: scalar) { cursor = at + 1 } else { missed.append(scalar) }
        }
        return missed
    }

    /// Block markers and inline delimiters removed; a numbered item's `N.` kept.
    static func expected(_ plan: String) -> [Unicode.Scalar] {
        var out = ""
        var fence: (mark: Character, length: Int)?
        for line in plan.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n", omittingEmptySubsequences: false) {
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
                if run >= 3, mark == "~" || !rest.dropFirst(run).contains("`") {
                    fence = (mark, run)
                    out += rest.dropFirst(run)
                    continue
                }
            }
            let marks = rest.filter { $0 != " " }
            if line.prefix(while: { $0 == " " }).count <= 3, marks.count >= 3, marks.allSatisfy({ $0 == "-" }) { continue }
            while rest.hasPrefix("> ") { rest = rest.dropFirst(2) }
            let hashes = rest.prefix { $0 == "#" }.count
            if (1...6).contains(hashes), rest.dropFirst(hashes).first == " " {
                rest = rest.dropFirst(hashes + 1)
            } else if rest.hasPrefix("- ") || rest.hasPrefix("* ") || rest.hasPrefix("+ ") {
                rest = rest.dropFirst(2)
            }
            out += inline(rest)
        }
        return out.unicodeScalars.filter { !$0.properties.isWhitespace }
    }

    static func inline(_ rest: Substring) -> String {
        var out = ""
        var i = rest.startIndex
        while i < rest.endIndex {
            if rest[i] == "`" {
                let run = rest[i...].prefix { $0 == "`" }
                var search = run.endIndex
                var closed: Range<Substring.Index>?
                while let found = rest[search...].firstIndex(of: "`") {
                    let closing = rest[found...].prefix { $0 == "`" }
                    if closing.count == run.count {
                        closed = found..<closing.endIndex
                        break
                    }
                    search = closing.endIndex
                }
                if let closed {
                    out += rest[run.endIndex..<closed.lowerBound]
                    i = closed.upperBound
                    continue
                }
            }
            if let mark = ["**", "_"].first(where: { rest[i...].hasPrefix($0) }), i == rest.startIndex || rest[rest.index(before: i)] == " " {
                let body = rest[rest.index(i, offsetBy: mark.count)...]
                if let close = body.range(of: mark), close.upperBound == rest.endIndex || rest[close.upperBound] == " " {
                    out += body[..<close.lowerBound]
                    i = close.upperBound
                    continue
                }
            }
            out.append(rest[i])
            i = rest.index(after: i)
        }
        return out
    }
}

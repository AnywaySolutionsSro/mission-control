import Foundation

/// Builds one list block from its item lines. Nesting deeper than
/// `MarkdownRenderer.Limits.listDepth` levels joins the deepest level; each item carries
/// its `MarkdownListMarker`. Items past `Limits.listItems` are dropped for one `…` item.
struct MarkdownListBuilder {
    private struct Level {
        let indent: Int
        var ordered: Bool
        var next: Int
    }

    let ordered: Bool
    let start: Int
    let baseIndent: Int
    private var levels: [Level]
    private var items: [AttributedString] = []
    private var marker: MarkdownListMarker
    private var lines: [Substring]
    private var dropped = false

    init(first: MarkdownLine.ListItem) {
        ordered = first.ordered
        start = first.number
        baseIndent = first.indent
        levels = [Level(indent: first.indent, ordered: first.ordered, next: first.number)]
        marker = MarkdownListMarker(depth: 0, label: "")
        lines = []
        marker = takeMarker(depth: 0)
        lines = [first.content]
    }

    /// Starts the next item; false when `item` begins a top-level list of the other kind.
    mutating func add(_ item: MarkdownLine.ListItem) -> Bool {
        while levels.count > 1, item.indent < levels[levels.count - 1].indent {
            levels.removeLast()
        }
        let deepest = levels[levels.count - 1]
        if item.indent > deepest.indent, levels.count < MarkdownRenderer.Limits.listDepth {
            levels.append(Level(indent: item.indent, ordered: item.ordered, next: item.number))
        } else if item.ordered != deepest.ordered {
            guard levels.count > 1 else { return false }
            levels[levels.count - 1] = Level(indent: deepest.indent, ordered: item.ordered, next: item.number)
        }
        flush()
        marker = takeMarker(depth: levels.count - 1)
        lines = [item.content]
        return true
    }

    /// Adds a wrapped or indented line to the current item.
    mutating func continueItem(_ line: Substring) {
        lines.append(line.drop { $0 == " " })
    }

    mutating func finish() -> MarkdownBlock {
        flush()
        if dropped {
            var more = AttributedString("…")
            more[MarkdownListMarkerKey.self] = MarkdownListMarker(depth: 0, label: "")
            items.append(more)
        }
        return ordered ? .numberedList(start: start, items) : .bulletList(items)
    }

    private mutating func takeMarker(depth: Int) -> MarkdownListMarker {
        let level = levels[depth]
        levels[depth].next += 1
        let label = level.ordered ? "\(level.next)." : (depth == 0 ? "•" : "◦")
        return MarkdownListMarker(depth: depth, label: label)
    }

    private mutating func flush() {
        guard items.count < MarkdownRenderer.Limits.listItems else {
            dropped = true
            return
        }
        var item = MarkdownInline.render(MarkdownLine.trimmed(lines.joined(separator: "\n")))
        item[MarkdownListMarkerKey.self] = marker
        items.append(item)
    }
}

import SwiftUI

/// Rendered assistant Markdown: one view per `MarkdownBlock`, stacked. Text is selectable
/// within each block (SwiftUI cannot select across separate `Text`s).
///
/// Made for a reply that grows (spec §8a.2, §8a.5):
/// - A block keeps its place in the stack, so the blocks before the one that grows keep
///   their views, their layout and any selection in them.
/// - Each block view is compared before it is drawn again (`MarkdownBlockView.==`); a closed
///   block of the same rendering is equal without looking at its text.
/// - `still` takes the implicit animation out of a transaction; a conversation row applies
///   it (`AssistantText`), so text that arrives never springs or fades.
public struct MarkdownBlocksView: View {
    let rendering: MarkdownRendering
    let pasteboard: PasteboardWriter

    public init(blocks: [MarkdownBlock], pasteboard: PasteboardWriter = .general) {
        self.init(rendering: MarkdownRendering(blocks: blocks), pasteboard: pasteboard)
    }

    init(rendering: MarkdownRendering, pasteboard: PasteboardWriter = .general) {
        self.rendering = rendering
        self.pasteboard = pasteboard
    }

    /// Renders `markdown` through `cache` (the shared one by default), as finished text.
    public init(markdown: String, cache: MarkdownCache = MarkdownRenderer.cache, pasteboard: PasteboardWriter = .general) {
        self.init(blocks: cache.blocks(for: markdown), pasteboard: pasteboard)
    }

    /// Renders the text of the conversation row `row`, which may still grow: only its open
    /// tail is parsed again (`MarkdownCache.rendering(for:row:)`).
    public init(
        markdown: String, row: String, cache: MarkdownCache = MarkdownRenderer.cache, pasteboard: PasteboardWriter = .general
    ) {
        self.init(rendering: cache.rendering(for: markdown, row: row), pasteboard: pasteboard)
    }

    var blocks: [MarkdownBlock] { rendering.blocks }

    public var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            ForEach(0..<rendering.count, id: \.self, content: block)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The view of the block at `offset`, compared before it is drawn again.
    func block(_ offset: Int) -> EquatableView<MarkdownBlockView> {
        MarkdownBlockView(block: rendering.block(at: offset), pasteboard: pasteboard, stamp: Self.stamp(of: rendering, at: offset))
            .equatable()
    }

    /// Takes the implicit animation out of a transaction: streamed text is never animated
    /// (spec §8a.5).
    nonisolated static func still(_ transaction: inout Transaction) {
        transaction.animation = nil
    }

    /// The stamp of the block at `offset`: set for a closed block of a rendering that names
    /// its generation, nil for an open one.
    static func stamp(of rendering: MarkdownRendering, at offset: Int) -> MarkdownBlockStamp? {
        guard let generation = rendering.generation, offset < rendering.closedCount else { return nil }
        return MarkdownBlockStamp(generation: generation, index: offset)
    }
}

/// Names a closed block without its content: two blocks with one stamp are the same block.
struct MarkdownBlockStamp: Hashable, Sendable {
    let generation: Int
    let index: Int
}

/// One block. Equal to another when both carry the same stamp, else when their blocks are
/// equal; the pasteboard writer is not compared (a view keeps the one it was made with).
struct MarkdownBlockView: View, Equatable {
    let block: MarkdownBlock
    let pasteboard: PasteboardWriter
    var stamp: MarkdownBlockStamp?

    nonisolated static func == (lhs: MarkdownBlockView, rhs: MarkdownBlockView) -> Bool {
        if let stamp = lhs.stamp, stamp == rhs.stamp { return true }
        return lhs.block == rhs.block
    }

    var body: some View {
        switch block {
        case .paragraph(let text):
            MarkdownText(text: text, font: Typography.body)
        case .heading(let level, let text):
            MarkdownText(text: text, font: Self.font(forHeading: level))
                .padding(.top, level <= 2 ? Metrics.xs : 0)
        case .bulletList(let items):
            MarkdownListView(items: items, ordered: false, start: 1)
        case .numberedList(let start, let items):
            MarkdownListView(items: items, ordered: true, start: start)
        case .code(let language, let text):
            CodeBlockView(language: language, text: text, pasteboard: pasteboard)
        case .table(let table):
            MarkdownTableView(table: table, pasteboard: pasteboard)
        case .quote(let text):
            MarkdownText(text: text, font: Typography.body, color: Palette.textSecondary)
                .padding(.leading, Metrics.md)
                .overlay(alignment: .leading) {
                    Capsule().fill(Palette.strokeStrong).frame(width: Metrics.accentWidth)
                }
        case .rule:
            Rectangle()
                .fill(Palette.strokeStrong)
                .frame(height: 1)
                .padding(.vertical, Metrics.xs)
        }
    }

    static func font(forHeading level: Int) -> Font {
        switch level {
        case 1: Typography.headline
        case 2: Typography.title
        default: Typography.bodyEmphasis
        }
    }
}

/// Selectable, wrapping inline text.
struct MarkdownText: View {
    let text: AttributedString
    let font: Font
    var color: Color = Palette.textPrimary

    var body: some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineSpacing(Metrics.xxs + 1)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A bullet or numbered list; nested items indent by their marker's depth.
struct MarkdownListView: View {
    static let markerWidth: CGFloat = 18

    let items: [AttributedString]
    let ordered: Bool
    let start: Int

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs + Metrics.xxs) {
            ForEach(Array(items.enumerated()), id: \.offset) { offset, item in
                let marker = Self.marker(for: item, at: offset, ordered: ordered, start: start)
                HStack(alignment: .firstTextBaseline, spacing: Metrics.sm - Metrics.xxs) {
                    Text(verbatim: marker.label)
                        .font(Typography.body.monospacedDigit())
                        .foregroundStyle(Palette.textTertiary)
                        .frame(minWidth: Self.markerWidth, alignment: .trailing)
                    MarkdownText(text: item, font: Typography.body)
                }
                .padding(.leading, CGFloat(marker.depth) * Metrics.lg)
            }
        }
    }

    /// The renderer's marker, or a top-level one for items built without it.
    static func marker(for item: AttributedString, at offset: Int, ordered: Bool, start: Int) -> MarkdownListMarker {
        item.runs.first?[MarkdownListMarkerKey.self]
            ?? MarkdownListMarker(depth: 0, label: ordered ? "\(start + offset)." : "•")
    }
}

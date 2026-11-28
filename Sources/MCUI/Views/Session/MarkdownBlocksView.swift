import SwiftUI

/// Rendered assistant Markdown: one view per `MarkdownBlock`, stacked. Text is selectable
/// within each block (SwiftUI cannot select across separate `Text`s).
public struct MarkdownBlocksView: View {
    let blocks: [MarkdownBlock]
    let pasteboard: PasteboardWriter

    public init(blocks: [MarkdownBlock], pasteboard: PasteboardWriter = .general) {
        self.blocks = blocks
        self.pasteboard = pasteboard
    }

    /// Renders `markdown` through `cache` (the shared one by default).
    public init(markdown: String, cache: MarkdownCache = MarkdownRenderer.cache, pasteboard: PasteboardWriter = .general) {
        self.init(blocks: cache.blocks(for: markdown), pasteboard: pasteboard)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                MarkdownBlockView(block: block, pasteboard: pasteboard)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One block.
struct MarkdownBlockView: View {
    let block: MarkdownBlock
    let pasteboard: PasteboardWriter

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

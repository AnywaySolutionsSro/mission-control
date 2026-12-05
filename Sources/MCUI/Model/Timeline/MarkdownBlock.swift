import Foundation

/// One block of rendered assistant Markdown: what the renderer produces and the bubble
/// draws. Inline runs are already sanitized, with links and images neutralized.
public enum MarkdownBlock: Hashable, Sendable {
    case paragraph(AttributedString)
    case heading(level: Int, AttributedString)
    case bulletList([AttributedString])
    case numberedList(start: Int, [AttributedString])
    case code(language: String?, text: String)
    case quote(AttributedString)
    case rule
    /// A GFM pipe table.
    case table(MarkdownTable)
}

extension MarkdownBlock {
    /// The block with no link left (Z3 I3): a link's text, and the URL shown beside it, stay as
    /// plain text that nothing opens. The Supervisor's replies and summaries are drawn so
    /// (`ProjectMarkdown`): text a model wrote never carries a clickable link.
    public var withoutLinks: MarkdownBlock {
        switch self {
        case .paragraph(let text): .paragraph(Self.inert(text))
        case .heading(let level, let text): .heading(level: level, Self.inert(text))
        case .bulletList(let items): .bulletList(items.map(Self.inert))
        case .numberedList(let start, let items): .numberedList(start: start, items.map(Self.inert))
        case .quote(let text): .quote(Self.inert(text))
        case .table(let table): .table(table.mapText(Self.inert))
        case .code, .rule: self
        }
    }

    /// `text` with every link taken off, and the link's colour and underline with it, so it
    /// reads as the text it is; the URL beside it keeps its muted colour.
    static func inert(_ text: AttributedString) -> AttributedString {
        var text = text
        for (link, range) in text.runs[\.link] where link != nil {
            text[range].foregroundColor = nil
            text[range].underlineStyle = nil
            text[range].link = nil
        }
        return text
    }
}

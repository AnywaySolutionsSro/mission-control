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
}

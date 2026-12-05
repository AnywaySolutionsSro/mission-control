import SwiftUI

/// Where the project page draws text the supervisor wrote, already sanitized by
/// `SupervisorText`.
///
/// What the supervisor writes at length (the summary, its replies in the thread and the
/// panel) is drawn by the session view's Markdown renderer with every link taken off
/// (`MarkdownBlock.withoutLinks`): a link's text and its URL show as plain text, and nothing
/// in it can be clicked. Images become text and are never fetched.
/// Everything else stays the plain, selectable source: the user's own messages, and text
/// clipped to a few lines, which blocks of Markdown cannot be.
struct ProjectMarkdown: View {
    let text: String
    /// For plain text; rendered Markdown has the conversation's own type.
    let font: Font
    let color: Color
    var lineLimit: Int?
    var rendersMarkdown = false

    var body: some View {
        if rendersMarkdown {
            MarkdownBlocksView(blocks: Self.blocks(text))
        } else {
            Text(verbatim: text)
                .font(font)
                .foregroundStyle(color)
                .lineSpacing(3)
                .lineLimit(lineLimit)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    /// The Markdown blocks of `text`, through the shared cache, with no link left.
    static func blocks(_ text: String, cache: MarkdownCache = MarkdownRenderer.cache) -> [MarkdownBlock] {
        cache.blocks(for: text).map(\.withoutLinks)
    }
}

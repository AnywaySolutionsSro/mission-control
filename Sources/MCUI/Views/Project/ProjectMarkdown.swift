import SwiftUI

/// Where the project page draws text the supervisor wrote, already sanitized by
/// `SupervisorText`.
///
/// What the supervisor writes at length (the summary, its replies in the thread) is drawn
/// by the session view's Markdown renderer, which keeps links and images as inert text.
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
            MarkdownBlocksView(markdown: text)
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
}

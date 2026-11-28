import SwiftUI

/// The seam where the supervisor's Markdown is drawn. For now it is the already-sanitized
/// source as plain, selectable text (links and images stay literal text, never live); the
/// session view's Markdown renderer replaces this body at integration.
struct ProjectMarkdown: View {
    /// Sanitized by `SupervisorText` before it gets here.
    let text: String
    let font: Font
    let color: Color
    var lineLimit: Int?

    var body: some View {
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

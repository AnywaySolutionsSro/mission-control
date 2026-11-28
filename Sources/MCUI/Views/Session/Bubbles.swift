import SwiftUI

/// Bubble sizing, words and timestamps as plain values.
enum BubbleText {
    /// A user bubble is at most this share of the reading column.
    static let userWidthFraction: CGFloat = 0.70
    /// An assistant bubble is at most this share of the reading column.
    static let assistantWidthFraction: CGFloat = 0.78
    /// Extra leading between lines, for the mockup's airy reading rhythm.
    static let lineSpacing: CGFloat = 4
    /// Both speakers' bubbles share one inset, on the 8-point grid.
    static let horizontalPadding: CGFloat = Metrics.lg
    static let verticalPadding: CGFloat = Metrics.md

    static func userLabel(_ text: String) -> String {
        "You: \(text)"
    }

    static func assistantLabel(_ text: String, agentName: String) -> String {
        "\(agentName): \(text)"
    }

    /// The hover tooltip: when the message was sent.
    static func timestamp(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}

/// Places one subview at most `fraction` of the proposed width, on the speaker's side.
/// The subview keeps its own (smaller) width when it needs less.
struct BubbleColumn: Layout {
    let fraction: CGFloat
    let alignment: HorizontalAlignment

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width * fraction, height: nil)).height }
        return CGSize(width: width, height: heights.reduce(0, max))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let offer = ProposedViewSize(width: bounds.width * fraction, height: nil)
        for subview in subviews {
            let size = subview.sizeThatFits(offer)
            let x = Self.originX(in: bounds, width: size.width, alignment: alignment)
            subview.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(size))
        }
    }

    static func originX(in bounds: CGRect, width: CGFloat, alignment: HorizontalAlignment) -> CGFloat {
        alignment == .trailing ? bounds.maxX - width : bounds.minX
    }
}

/// The user's message: trailing, accent-tinted, shown literally (never as Markdown). Lines
/// that name an attachment this client sent show as its thumbnail instead.
struct UserBubble: View {
    let text: String
    let at: Date
    /// Attachments this client sent, by host path.
    var known: [String: ComposerAttachment] = [:]

    var body: some View {
        let split = BubbleAttachmentMatch.split(text, known: known)
        BubbleColumn(fraction: BubbleText.userWidthFraction, alignment: .trailing) {
            VStack(alignment: .leading, spacing: Metrics.sm) {
                if !split.attachments.isEmpty {
                    BubbleAttachments(attachments: split.attachments)
                }
                if !split.text.isEmpty {
                    Text(verbatim: split.text)
                        .font(Typography.body)
                        .lineSpacing(BubbleText.lineSpacing)
                        .foregroundStyle(Palette.textPrimary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, BubbleText.horizontalPadding)
            .padding(.vertical, BubbleText.verticalPadding)
            .flatLayer(BubbleShape.user(), fill: Palette.accentSoft, stroke: Palette.accent.opacity(0.25))
            .help(BubbleText.timestamp(at))
            .modifier(CopyOnHover(text: text, alignment: .topLeading))
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: BubbleText.userLabel(text)))
    }
}

/// The agent's reply: leading, on a panel layer.
struct AssistantBubble: View {
    let text: String
    let at: Date
    let agentName: String

    var body: some View {
        BubbleColumn(fraction: BubbleText.assistantWidthFraction, alignment: .leading) {
            AssistantText(text: text)
                .padding(.horizontal, BubbleText.horizontalPadding)
                .padding(.vertical, BubbleText.verticalPadding)
                .flatLayer(BubbleShape.assistant())
                .help(BubbleText.timestamp(at))
                .modifier(CopyOnHover(text: text, alignment: .topTrailing))
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: BubbleText.assistantLabel(text, agentName: agentName)))
    }
}

/// The assistant's text, rendered as Markdown through the shared cache (each reply is
/// parsed once however often the conversation redraws).
struct AssistantText: View {
    let text: String

    var body: some View {
        MarkdownBlocksView(markdown: text)
    }
}

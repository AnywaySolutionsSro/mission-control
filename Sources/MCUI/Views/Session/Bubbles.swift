import MCProtocol
import SwiftUI
import Synchronization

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

    static func userLabel(_ text: String, author: MessageAuthor? = nil) -> String {
        guard let author else { return "You: \(text)" }
        return "\(authorChip(author)): \(text)"
    }

    /// The chip on a message the user did not type.
    static func authorChip(_ author: MessageAuthor) -> String {
        switch author {
        case .supervisor: "Supervisor, under your grant"
        case .unknown: "Not typed by you"
        }
    }

    static func authorHelp(_ author: MessageAuthor) -> String {
        switch author {
        case .supervisor: "The Supervisor sent this under a standing grant you gave, not you"
        case .unknown: "Someone other than you sent this"
        }
    }

    static func assistantLabel(_ text: String, agentName: String) -> String {
        "\(agentName): \(text)"
    }

    /// Formatted timestamps kept, so a bubble drawn again (a reply that streams) formats
    /// its date once. Emptied when full.
    static let timestampsKept = 512
    private static let timestamps = Mutex<[Date: String]>([:])

    /// The hover tooltip: when the message was sent.
    static func timestamp(_ date: Date) -> String {
        timestamps.withLock { kept in
            if let known = kept[date] { return known }
            if kept.count >= timestampsKept {
                kept = [:]
            }
            let text = date.formatted(date: .abbreviated, time: .shortened)
            kept[date] = text
            return text
        }
    }

    /// Timestamps kept now.
    static var timestampCount: Int { timestamps.withLock(\.count) }
}

/// Places one subview at most `fraction` of the proposed width, on the speaker's side.
/// The subview keeps its own (smaller) width when it needs less.
///
/// A subview is measured once per width and the answer is reused to place it: the cache
/// lasts until SwiftUI says the subviews changed (it then starts empty), so a finished
/// bubble is not measured again while it stays on screen (spec §8a.2).
struct BubbleColumn: Layout {
    /// Widths remembered per column: a resize passes through a few.
    static let widthsKept = 4

    let fraction: CGFloat
    let alignment: HorizontalAlignment

    func makeCache(subviews: Subviews) -> RowHeightCache {
        RowHeightCache(capacity: Self.widthsKept)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout RowHeightCache) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        let heights = subviews.indices.map { index in
            Self.size(of: subviews, index, width: width * fraction, cache: &cache).height
        }
        return CGSize(width: width, height: heights.reduce(0, max))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout RowHeightCache) {
        for index in subviews.indices {
            let size = Self.size(of: subviews, index, width: bounds.width * fraction, cache: &cache)
            let x = Self.originX(in: bounds, width: size.width, alignment: alignment)
            subviews[index].place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(size))
        }
    }

    /// One subview's size at `width`, from `cache` or measured: sizing and placing share it.
    private static func size(of subviews: Subviews, _ index: Int, width: CGFloat, cache: inout RowHeightCache) -> CGSize {
        fitted(index, width: width, cache: &cache) { subviews[index].sizeThatFits($0) }
    }

    /// Subview `index`'s size when offered `width`, measured only when `cache` has no answer.
    static func fitted(
        _ index: Int, width: CGFloat, cache: inout RowHeightCache, measure: (ProposedViewSize) -> CGSize
    ) -> CGSize {
        cache.size(for: "\(index)@\(width)", width: width, revision: 0) {
            measure(ProposedViewSize(width: width, height: nil))
        }
    }

    static func originX(in bounds: CGRect, width: CGFloat, alignment: HorizontalAlignment) -> CGFloat {
        alignment == .trailing ? bounds.maxX - width : bounds.minX
    }
}

/// The user's message: trailing, accent-tinted, shown literally (never as Markdown). Lines
/// that name an attachment this client sent show as its thumbnail instead. A message someone
/// else sent (the Supervisor under a grant, `TimelineItem.author`) carries a chip saying so.
struct UserBubble: View {
    let text: String
    let at: Date
    /// Attachments this client sent, by host path.
    var known: [String: ComposerAttachment] = [:]
    /// Who sent it, when the user did not.
    var author: MessageAuthor?

    var body: some View {
        let split = BubbleAttachmentMatch.split(text, known: known)
        BubbleColumn(fraction: BubbleText.userWidthFraction, alignment: .trailing) {
            VStack(alignment: .leading, spacing: Metrics.sm) {
                if let author {
                    Chip(text: BubbleText.authorChip(author), tone: .violet, symbol: "key")
                        .help(BubbleText.authorHelp(author))
                }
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
        .accessibilityLabel(Text(verbatim: BubbleText.userLabel(text, author: author)))
    }
}

/// The agent's reply: leading, on a panel layer.
struct AssistantBubble: View {
    let text: String
    let at: Date
    let agentName: String
    /// The conversation row this reply is, when it is one: its text may still grow.
    var rowId: String?

    var body: some View {
        BubbleColumn(fraction: BubbleText.assistantWidthFraction, alignment: .leading) {
            AssistantText(text: text, rowId: rowId)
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

/// The assistant's text, rendered as Markdown through the shared cache: each reply is
/// parsed once however often the conversation redraws. A conversation row that grows is
/// parsed from its last closed block, and its text is never animated as it arrives.
struct AssistantText: View {
    let text: String
    var rowId: String?

    var body: some View {
        if let rowId {
            MarkdownBlocksView(markdown: text, row: rowId)
                .transaction(MarkdownBlocksView.still)
        } else {
            MarkdownBlocksView(markdown: text)
        }
    }
}

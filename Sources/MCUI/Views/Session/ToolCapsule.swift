import MCProtocol
import SwiftUI

/// How a capsule is tinted: by status, edits green once they succeed.
enum ToolTone: Hashable {
    case running, neutral, edit, failed

    static func of(_ call: ToolCallRow) -> ToolTone {
        switch call.status {
        case .running: .running
        case .failed: .failed
        case .succeeded: ToolText.isEdit(call) ? .edit : .neutral
        }
    }

    var fill: Color {
        switch self {
        case .running: Palette.accentSoft
        case .neutral: Layers.panel
        case .edit: Palette.successSoft
        case .failed: Palette.dangerSoft
        }
    }

    var stroke: Color {
        switch self {
        case .running: Palette.accent.opacity(0.25)
        case .neutral: Palette.stroke
        case .edit: Palette.success.opacity(0.22)
        case .failed: Palette.danger.opacity(0.30)
        }
    }

    /// The icon's colour.
    var ink: Color {
        switch self {
        case .running: Palette.accent
        case .neutral: Palette.textSecondary
        case .edit: Palette.success
        case .failed: Palette.danger
        }
    }

    /// The title's colour.
    var text: Color {
        switch self {
        case .neutral, .running: Palette.textPrimary
        case .edit: Palette.success
        case .failed: Palette.danger
        }
    }
}

/// A run of consecutive tool calls: capsules that wrap onto more lines as needed.
struct ToolStrip: View {
    let calls: [ToolCallRow]
    /// Ring the failed capsules, so the one that failed stands out once the strip opens.
    let highlightsFailures: Bool

    var body: some View {
        FlowLayout(spacing: Metrics.sm) {
            ForEach(calls, content: capsule)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: ToolText.stripLabel(calls)))
    }

    func capsule(_ call: ToolCallRow) -> ToolCapsule {
        ToolCapsule(call: call, isHighlighted: highlightsFailures && call.status == .failed)
    }
}

/// One tool call: its symbol (a spinner while it runs), a one-line title, the line counts
/// for an edit. Clicking it opens the call's detail in a popover.
struct ToolCapsule: View {
    static let maxTitleWidth: CGFloat = 340
    /// One height for every capsule, so wrapped lines keep an even rhythm.
    static let height: CGFloat = 28

    let call: ToolCallRow
    /// A full-strength ring in the capsule's own tone (a failure in a strip just opened).
    var isHighlighted = false
    @State private var isShowingDetail = false

    var body: some View {
        let tone = ToolTone.of(call)
        Button(action: toggleDetail) {
            HStack(spacing: Metrics.sm - 1) {
                icon(tone)
                Text(verbatim: ToolText.title(call))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(tone.text)
                    .frame(maxWidth: Self.maxTitleWidth, alignment: .leading)
                    .fixedSize()
                counts(tone)
                if call.status == .failed {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Palette.danger)
                }
            }
            .font(Typography.secondary)
            .padding(.horizontal, Metrics.md)
            .frame(height: Self.height)
        }
        .buttonStyle(ToolCapsuleStyle(tone: tone))
        .overlay {
            if isHighlighted {
                Capsule().strokeBorder(tone.ink, lineWidth: 1.5).allowsHitTesting(false)
            }
        }
        .help(ToolText.help(call))
        .popover(isPresented: $isShowingDetail, arrowEdge: .bottom, content: detail)
    }

    @ViewBuilder private func icon(_ tone: ToolTone) -> some View {
        if call.status == .running {
            ProgressView().controlSize(.mini).tint(tone.ink)
        } else {
            Image(systemName: call.symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tone.ink)
        }
    }

    /// `+12 −4`, in the capsule's own colour (green once the edit succeeded).
    @ViewBuilder private func counts(_ tone: ToolTone) -> some View {
        if let added = ToolText.added(call) {
            Text(verbatim: added).font(Typography.numeric).foregroundStyle(tone.text)
        }
        if let removed = ToolText.removed(call) {
            Text(verbatim: removed).font(Typography.numeric).foregroundStyle(tone.text.opacity(0.8))
        }
    }

    func toggleDetail() {
        isShowingDetail.toggle()
    }

    func detail() -> ToolDetailView {
        ToolDetailView(call: call)
    }
}

/// Lays subviews out left to right, starting a new line when the next one would not fit.
struct FlowLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = Self.frames(sizes: sizes(subviews), width: proposal.replacingUnspecifiedDimensions().width, spacing: spacing)
        return Self.bounding(frames)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = Self.frames(sizes: sizes(subviews), width: bounds.width, spacing: spacing)
        for (subview, frame) in zip(subviews, frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(frame.size)
            )
        }
    }

    private func sizes(_ subviews: Subviews) -> [CGSize] {
        subviews.map { $0.sizeThatFits(.unspecified) }
    }

    /// Each item's frame: on the current line while it fits within `width`, else on the
    /// next; an item wider than `width` gets a line of its own, clamped to `width`.
    static func frames(sizes: [CGSize], width: CGFloat, spacing: CGFloat) -> [CGRect] {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        for size in sizes {
            let itemWidth = min(size.width, width)
            if x > 0, x + itemWidth > width {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }
            frames.append(CGRect(x: x, y: y, width: itemWidth, height: size.height))
            x += itemWidth + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return frames
    }

    static func bounding(_ frames: [CGRect]) -> CGSize {
        let union = frames.reduce(CGRect.null) { $0.union($1) }
        return union.isNull ? .zero : CGSize(width: union.maxX, height: union.maxY)
    }
}

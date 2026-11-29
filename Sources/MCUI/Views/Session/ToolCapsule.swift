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

/// Part of a strip: capsules that flow together, or one call with the work made under it.
enum ToolStripRun: Identifiable, Equatable {
    /// `id` is the first call's.
    case flow(id: String, calls: [ToolCallRow])
    case nested(ToolCallRow)

    var id: String {
        switch self {
        case .flow(let id, _): id
        case .nested(let call): call.id
        }
    }

    /// Consecutive calls without children flow together; each call with children is a run
    /// of its own.
    static func runs(_ calls: [ToolCallRow]) -> [ToolStripRun] {
        var runs: [ToolStripRun] = []
        var flat: [ToolCallRow] = []
        for call in calls {
            if call.children.isEmpty {
                flat.append(call)
                continue
            }
            if !flat.isEmpty {
                runs.append(.flow(id: flat[0].id, calls: flat))
                flat = []
            }
            runs.append(.nested(call))
        }
        return flat.isEmpty ? runs : runs + [.flow(id: flat[0].id, calls: flat)]
    }
}

/// A run of consecutive tool calls: capsules that wrap onto more lines as needed, and a
/// subagent's calls nested under the call that started it.
struct ToolStrip: View {
    /// A subagent shows this many of its newest calls; the rest are counted, and a click
    /// on the count shows all the store still keeps.
    static let childLimit = 24
    static let showAllHelp = "Show all steps"
    static let showFewerTitle = "Show fewer"

    let calls: [ToolCallRow]
    /// Ring the failed capsules, so the one that failed stands out once the strip opens.
    let highlightsFailures: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            ForEach(ToolStripRun.runs(calls), content: run)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: ToolText.stripLabel(calls)))
    }

    @ViewBuilder func run(_ run: ToolStripRun) -> some View {
        switch run {
        case .flow(_, let calls):
            FlowLayout(spacing: Metrics.sm) {
                ForEach(calls, content: capsule)
            }
        case .nested(let parent):
            NestedToolSteps(parent: parent, highlightsFailures: highlightsFailures)
        }
    }

    /// The children drawn: the newest `childLimit`, or all of them.
    static func shownChildren(_ parent: ToolCallRow, showsAll: Bool) -> ArraySlice<ToolCallRow> {
        showsAll ? ArraySlice(parent.children) : parent.children.suffix(childLimit)
    }

    static func hiddenText(_ count: Int) -> String {
        count == 1 ? "1 earlier step" : "\(count) earlier steps"
    }

    func capsule(_ call: ToolCallRow) -> ToolCapsule {
        Self.capsule(call, highlightsFailures: highlightsFailures)
    }

    static func capsule(_ call: ToolCallRow, highlightsFailures: Bool) -> ToolCapsule {
        ToolCapsule(call: call, isHighlighted: highlightsFailures && call.status == .failed)
    }
}

/// A call and the calls made under it (a subagent's work), indented behind a hairline: the
/// newest `ToolStrip.childLimit`, or every one the store keeps. The steps not shown are
/// counted on a line above; a click on it shows all, and "Show fewer" goes back.
struct NestedToolSteps: View {
    let parent: ToolCallRow
    let highlightsFailures: Bool
    @State private var showsAll = false

    var body: some View {
        content(showsAll: showsAll)
    }

    func content(showsAll: Bool) -> some View {
        let shown = ToolStrip.shownChildren(parent, showsAll: showsAll)
        let hidden = parent.stepCount - 1 - shown.count
        return VStack(alignment: .leading, spacing: Metrics.xs + 2) {
            capsule(parent)
            HStack(alignment: .top, spacing: Metrics.md) {
                Capsule().fill(Palette.stroke).frame(width: 2).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    if showsAll {
                        Button(ToolStrip.showFewerTitle, action: toggle)
                            .buttonStyle(.plain)
                            .font(Typography.small)
                            .foregroundStyle(Palette.textTertiary)
                    }
                    if hidden > 0 {
                        hiddenLine(hidden, showsAll: showsAll)
                    }
                    FlowLayout(spacing: Metrics.sm) {
                        ForEach(shown, content: capsule)
                    }
                }
            }
            .padding(.leading, Metrics.md)
        }
    }

    /// "12 earlier steps": a button that shows them, or plain text when every kept step
    /// is shown already (the store keeps no more).
    @ViewBuilder func hiddenLine(_ count: Int, showsAll: Bool) -> some View {
        let text = Text(verbatim: ToolStrip.hiddenText(count))
            .font(Typography.small)
            .foregroundStyle(Palette.textTertiary)
        if showsAll {
            text
        } else {
            Button(action: toggle) { text }
                .buttonStyle(.plain)
                .help(ToolStrip.showAllHelp)
        }
    }

    /// Shows every kept step, or only the newest again.
    func toggle() {
        showsAll.toggle()
    }

    func capsule(_ call: ToolCallRow) -> ToolCapsule {
        ToolStrip.capsule(call, highlightsFailures: highlightsFailures)
    }
}

/// One tool call: its symbol (a spinner while it runs), a one-line title, the line counts
/// for an edit. Clicking it opens the call's detail in a popover.
struct ToolCapsule: View {
    static let maxTitleWidth: CGFloat = 340
    /// After the title of a call whose input the user changed before it ran.
    static let editedLabel = "edited"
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
                if call.isEdited {
                    Text(verbatim: Self.editedLabel)
                        .font(Typography.small)
                        .foregroundStyle(tone.text.opacity(0.7))
                }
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

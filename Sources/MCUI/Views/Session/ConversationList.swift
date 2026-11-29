import SwiftUI

/// The conversation: a lazily built column of rows, anchored at the bottom, that follows
/// new rows while the user is at the bottom and offers "↓ N new" while they read history.
/// The rows are the store's tail window; "Show earlier" asks it to grow.
struct ConversationList: View {
    /// The reading column fills the window (the user wants the room a wide window gives);
    /// only the session view's side margins hold it in.
    static let maxContentWidth: CGFloat = .infinity
    static let rowSpacing: CGFloat = Metrics.lg
    /// Room beside the rows for the turn cursor's hairline. The session view pulls the
    /// list out by as much, so the rows' edges stay on the reading column.
    static let gutter: CGFloat = Metrics.sm

    let rows: [TimelineRow]
    let hasEarlier: Bool
    let follow: TailFollowInput
    var agentName = "Claude"
    /// The turn cursor's row (`j`/`k`): marked with an accent hairline and scrolled to the
    /// centre; nil follows the tail again.
    var cursorId: String?
    /// Messages sent but not yet in the conversation, drawn below its rows.
    var queued: [QueuedBubbleModel] = []
    /// A queued bubble's "Send now"; nil hides it (not a working Claude session).
    var onSendNow: (() -> Void)?
    var onOpenTerminal: () -> Void = {}
    /// Attachments this client sent, by host path: shown as thumbnails in the user's bubbles.
    var attachments: [String: ComposerAttachment] = [:]
    /// Which tool strips are open; a strip's line asks `onToggleStrip` to open or fold it.
    var expansion = StripExpansion.collapsed
    var onToggleStrip: ((String) -> Void)?
    let onShowEarlier: () -> Void

    @State private var position = ScrollPosition(idType: String.self, edge: .bottom)
    @State private var phase: ScrollPhase = .idle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: Self.rowSpacing) {
                if hasEarlier {
                    showEarlier
                }
                ForEach(rows, content: markedRow)
                ForEach(queued) { message in
                    QueuedBubble(
                        message: message, agentName: agentName, onSendNow: onSendNow, onOpenTerminal: onOpenTerminal)
                }
            }
            .scrollTargetLayout()
            .animation(Interaction.rowAnimation(reduceMotion: reduceMotion), value: rows.last?.id)
            // Room above for a hovered bubble's copy button, and beside for the cursor.
            .padding(.vertical, Metrics.sm)
            .padding(.horizontal, Self.gutter)
            .frame(maxWidth: Self.maxContentWidth + 2 * Self.gutter)
            .frame(maxWidth: .infinity)
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .onScrollPhaseChange(phaseChanged)
        .onScrollGeometryChange(for: Bool.self, of: TailFollowLogic.isNearBottom, action: nearBottomChanged)
        .onChange(of: TailFollowLogic.tailKey(rows), followTail)
        .onChange(of: queued.map(\.id), followTail)
        .onChange(of: cursorId, cursorMoved)
        .overlay(alignment: .bottom) {
            if !follow.isFollowing {
                newItemsPill
            }
        }
    }

    func row(_ row: TimelineRow) -> TimelineRowView {
        TimelineRowView(
            row: row, agentName: agentName, attachments: attachments, expansion: expansion, onToggleStrip: onToggleStrip)
    }

    /// The row, with the turn cursor's accent hairline on its leading edge.
    func markedRow(_ row: TimelineRow) -> some View {
        self.row(row)
            .transition(Interaction.rowTransition(reduceMotion: reduceMotion))
            .overlay(alignment: .leading) {
                if row.id == cursorId {
                    Capsule()
                        .fill(Palette.accent)
                        .frame(width: 2)
                        .offset(x: -Self.gutter + 1)
                        .accessibilityHidden(true)
                }
            }
    }

    /// The cursor moved: centre its row, or back to the newest row when it was cleared.
    func cursorMoved() {
        if let cursorId {
            position.scrollTo(id: cursorId, anchor: .center)
        } else {
            position.scrollTo(edge: .bottom)
        }
    }

    private var showEarlier: some View {
        Button(action: onShowEarlier) {
            PillLabel(title: "Show earlier", symbol: "arrow.up", key: nil)
        }
        .buttonStyle(PillStyle(kind: .quiet))
        .frame(maxWidth: .infinity)
    }

    private var newItemsPill: some View {
        Button(action: jumpToLatest) {
            Text(verbatim: TailFollowLogic.pillTitle(unseen: follow.unseenCount))
                .font(Typography.bodyEmphasis)
                .foregroundStyle(Palette.accent)
                .padding(.horizontal, Metrics.md + 2)
                .frame(height: Metrics.controlHeight)
                .flatLayer(Capsule(), fill: Palette.surface, stroke: Palette.strokeStrong)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: TailFollowLogic.pillAccessibilityLabel(unseen: follow.unseenCount)))
        .padding(.bottom, Metrics.md)
    }

    func phaseChanged(_ old: ScrollPhase, _ new: ScrollPhase) {
        phase = new
    }

    func nearBottomChanged(_ old: Bool, _ new: Bool) {
        report(nearBottom: new, phase: phase)
    }

    /// Reports the position only when the user moved the list.
    func report(nearBottom: Bool, phase: ScrollPhase) {
        if TailFollowLogic.isUserDriven(phase) {
            follow.onUserScroll(nearBottom)
        }
    }

    /// A row arrived or the last strip grew: stay at the bottom while following.
    func followTail() {
        if follow.isFollowing {
            position.scrollTo(edge: .bottom)
        }
    }

    func jumpToLatest() {
        position.scrollTo(edge: .bottom)
        follow.onJumpToLatest()
    }
}

/// One row of the conversation.
struct TimelineRowView: View {
    let row: TimelineRow
    var agentName = "Claude"
    var attachments: [String: ComposerAttachment] = [:]
    var expansion = StripExpansion.collapsed
    var onToggleStrip: ((String) -> Void)?

    var body: some View {
        switch row {
        case .user(_, let at, let text):
            UserBubble(text: text, at: at, known: attachments)
        case .assistant(_, let at, let text):
            VStack(alignment: .leading, spacing: Metrics.sm) {
                AssistantBubble(text: text, at: at, agentName: agentName)
                MentionedArtifactChips(text: text)
            }
        case .tools(let id, let calls):
            if let call = calls.first, let question = call.question {
                QuestionExchangeView(call: call, question: question, agentName: agentName)
            } else {
                ToolStepsView(
                    calls: calls, isExpanded: expansion.isExpanded(id),
                    highlightsFailures: !expansion.expandsByDefault, onToggle: toggle)
            }
        }
    }

    /// The strip's line was clicked.
    func toggle() {
        onToggleStrip?(row.id)
    }
}

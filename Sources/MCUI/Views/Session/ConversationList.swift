import MCProtocol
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
    var pending: [SentInput] = []
    /// A pending message's "Take back" and "Send again"; nil hides them (read-only).
    var pendingActions: PendingInputActions?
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
                ForEach(pending) { input in
                    PendingInputBubble(input: input, agentName: agentName, actions: pendingActions)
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
        // Only while following: a reading user's line never moves as a row below grows.
        .defaultScrollAnchor(follow.isFollowing ? .bottom : nil, for: .sizeChanges)
        .onScrollPhaseChange(phaseChanged)
        .onScrollGeometryChange(for: Bool.self, of: TailFollowLogic.isNearBottom, action: nearBottomChanged)
        .onChange(of: TailFollowLogic.tailKey(rows), followTail)
        .onChange(of: pending.map(\.id), followTail)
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
                QuestionExchangeView(call: call, question: question)
            } else {
                ToolStepsView(
                    calls: calls, isExpanded: expansion.isExpanded(id),
                    highlightsFailures: !expansion.expandsByDefault, onToggle: toggle)
            }
        case .notice(_, let at, let text):
            NoticeRow(text: text, at: at)
        }
    }

    /// The strip's line was clicked.
    func toggle() {
        onToggleStrip?(row.id)
    }
}

/// What happened to the session, between the turns: a thin centred line with hairlines.
struct NoticeRow: View {
    let text: String
    let at: Date

    var body: some View {
        HStack(spacing: Metrics.md) {
            hairline
            Text(verbatim: text)
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
                .help(BubbleText.timestamp(at))
            hairline
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: text))
    }

    private var hairline: some View {
        Rectangle().fill(Palette.stroke).frame(height: 1).frame(maxWidth: 120)
    }
}

/// What a pending message's buttons do, by the message's `clientId`.
struct PendingInputActions {
    let takeBack: (UUID) -> Void
    let sendAgain: (UUID) -> Void
}

/// Words of a pending message.
enum PendingInputText {
    /// The bubble's text is drawn at this opacity: not in the conversation yet.
    static let dimmed: Double = 0.55

    static func status(for state: InputState?, agentName: String) -> String {
        switch state {
        case nil: "Sending to \(agentName)"
        case .queued: "\(agentName) reads it after the current step"
        case .delivered: "Delivered into the current step"
        case .dropped: "Not delivered: the turn was stopped"
        }
    }

    static func symbol(for state: InputState?) -> String {
        switch state {
        case nil: "arrow.up.circle"
        case .queued: "clock"
        case .delivered: "checkmark.circle"
        case .dropped: "exclamationmark.circle"
        }
    }

    /// The bubble's one button, if its state has one.
    static func action(for state: InputState?) -> String? {
        switch state {
        case .queued: "Take back"
        case .dropped: "Send again"
        case nil, .delivered: nil
        }
    }
}

/// A message sent into the session that its conversation does not show yet: the user's
/// bubble, dimmed, and one line on what became of it, with "Take back" while it waits and
/// "Send again" once an interrupt dropped it.
struct PendingInputBubble: View {
    let input: SentInput
    let agentName: String
    let actions: PendingInputActions?

    var body: some View {
        VStack(alignment: .trailing, spacing: Metrics.xs) {
            BubbleColumn(fraction: BubbleText.userWidthFraction, alignment: .trailing) {
                Text(verbatim: TimelineText.user(input.text))
                    .font(Typography.body)
                    .lineSpacing(BubbleText.lineSpacing)
                    .foregroundStyle(Palette.textPrimary.opacity(PendingInputText.dimmed))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, BubbleText.horizontalPadding)
                    .padding(.vertical, BubbleText.verticalPadding)
                    .flatLayer(BubbleShape.user(), fill: Palette.neutralSoft, stroke: Palette.strokeStrong)
                    .help(BubbleText.timestamp(input.sentAt))
            }
            caption
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: status + ": " + input.text))
    }

    private var status: String {
        PendingInputText.status(for: input.state, agentName: agentName)
    }

    private var caption: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: PendingInputText.symbol(for: input.state))
                .font(.system(size: 11, weight: .semibold))
            Text(verbatim: status).font(Typography.small)
            if actions != nil, let title = PendingInputText.action(for: input.state) {
                Button(action: act) {
                    PillLabel(title: title, symbol: input.state == .dropped ? "arrow.clockwise" : "arrow.uturn.backward", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .fixedSize()
            }
        }
        .foregroundStyle(input.state == .dropped ? Palette.warning : Palette.textSecondary)
        // Room for the pill's outline at the column's edge.
        .padding(.trailing, 1)
    }

    /// The button: "Take back" while it waits, "Send again" once dropped.
    func act() {
        guard let actions else { return }
        switch input.state {
        case .queued: actions.takeBack(input.id)
        case .dropped: actions.sendAgain(input.id)
        case nil, .delivered: return
        }
    }
}

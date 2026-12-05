import MCProtocol
import SwiftUI

/// The conversation: a lazily built column of rows, anchored at the bottom, that follows
/// new rows while the user is at the bottom and offers "↓ N new" while they read history.
/// The rows are the store's tail window; "Show earlier" asks it to grow.
///
/// Built for text that streams (spec §8a.2, §8a.5):
/// - Rows keep their ids, and each row view is compared before it is drawn again
///   (`TimelineRowView.==`), so an update draws the one row it changed.
/// - No row reads its own geometry.
/// - While the user reads history, the list's `ScrollPosition` names a row (SwiftUI records
///   the user's scroll by row id), and SwiftUI keeps that row where it is as rows below
///   grow and rows above are added. The position holds the row, not `sizeChangeAnchor`;
///   the list never scrolls itself while not following.
/// - While a side panel moves (`conversationWidthChange`, `PanelMotion`), the rows hold one
///   width (`HeldWidth`): the narrower of the list's width when the move began and its end
///   width. The list's frame changes on each frame; its rows are measured once at most
///   during the move (on the first frame, when it narrows), so none is ever cut.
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
    /// Messages sent but not yet confirmed. A message whose echo is among the rows (at
    /// their tail) is drawn there, dimmed with its chip; one without an echo is drawn below
    /// the rows.
    var pending: [PendingChip] = []
    /// The rows that are echoes (`TimelineStore.isLocal`): drawn with their chip while they
    /// have one, and never offering rewind or fork.
    var localIds: Set<String> = []
    /// A pending message's "Take back" and "Send again"; nil hides them (read-only).
    var pendingActions: PendingInputActions?
    /// Attachments this client sent, by host path: shown as thumbnails in the user's bubbles.
    var attachments: [String: ComposerAttachment] = [:]
    /// Which tool strips are open; a strip's line asks `onToggleStrip` to open or fold it.
    var expansion = StripExpansion.collapsed
    var onToggleStrip: ((String) -> Void)?
    /// A user message's menu (rewind, fork); nil leaves it out (read-only).
    var userRowActions: UserRowActions?
    /// The user messages someone else sent (`TimelineStore.authors`): their bubbles say who.
    var authors: [String: MessageAuthor] = [:]
    /// A rewind's question, drawn under the message it goes back to.
    var rewind: RewindBar?
    let onShowEarlier: () -> Void

    @State private var position = ScrollPosition(idType: String.self, edge: .bottom)
    @State private var phase: ScrollPhase = .idle
    /// What the list last drew and where it sat, read without redrawing it.
    @State private var seen = Seen()

    /// The rows' ends as last drawn and the last distance from the bottom. A reference, so
    /// writing it on every geometry change never redraws the list.
    final class Seen {
        var ends: TailFollowLogic.Ends?
        var distanceFromBottom: CGFloat = 0
        /// The list's width as last laid out.
        var width: CGFloat = 0
        /// The list's width when the panel's move began.
        var start: CGFloat?
        /// Whether the move that began the hold narrowed the list.
        var startsNarrowing = false
        /// The width the rows hold while the panel moves.
        var held: CGFloat?

        /// The rows' width while a panel moves and the list's width changes by `change`: the
        /// narrower of the start width and the end width, and never wider than it was
        /// during this hold. A change against the first one's direction is a reversal back
        /// to where the hold began, so its end width is the start width. At rest, none: the
        /// rows fill the list. (`HeldWidth` also never lays them out wider than offered.)
        func heldWidth(change: CGFloat?) -> CGFloat? {
            guard let change else {
                start = nil
                held = nil
                return nil
            }
            if start == nil, width > 0 {
                start = width
                startsNarrowing = change < 0
            }
            guard let start else { return nil }
            let reversed = (change < 0) != startsNarrowing
            let target = reversed ? start : start + min(0, change)
            held = min(held ?? target, target)
            return held
        }
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.conversationWidthChange) private var widthChange
    @Environment(\.renderProbe) private var probe

    var body: some View {
        let _ = probe?.note(.conversationList)
        SizingProbe(probe: probe) { list }
    }

    private var list: some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: Self.rowSpacing) {
                if hasEarlier {
                    showEarlier
                }
                ForEach(rows, content: markedRow)
                ForEach(Self.unechoed(pending, localIds: localIds)) { chip in
                    PendingInputBubble(chip: chip, agentName: agentName, actions: pendingActions)
                }
            }
            .scrollTargetLayout()
            // Only rows arriving at the tail move; a reset or rows loaded above do not.
            .animation(
                TailFollowLogic.rowAnimation(from: seen.ends, to: rows, reduceMotion: reduceMotion), value: rows.last?.id)
            // Room above for a hovered bubble's copy button, and beside for the cursor.
            .padding(.vertical, Metrics.sm)
            .padding(.horizontal, Self.gutter)
            .frame(maxWidth: Self.maxContentWidth + 2 * Self.gutter)
            .frame(maxWidth: .infinity)
            .modifier(HoldsWidth(width: seen.heldWidth(change: widthChange)))
        }
        .onGeometryChange(for: CGFloat.self, of: \.size.width, action: widthChanged)
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(Self.sizeChangeAnchor(isFollowing: follow.isFollowing), for: .sizeChanges)
        .onScrollPhaseChange(phaseChanged)
        .onScrollGeometryChange(for: ListMetrics.self, of: ListMetrics.init, action: geometryChanged)
        .onChange(of: TailFollowLogic.Ends(rows), initial: true, rowsChanged)
        .onChange(of: TailFollowLogic.tailKey(rows), followTail)
        .onChange(of: pending.map(\.id), followTail)
        .onChange(of: cursorId, cursorMoved)
        .onChange(of: follow.isFollowing, followingChanged)
        .onAppear(perform: appeared)
        .overlay(alignment: .bottom) {
            if follow.follower.showsJumpToLatest {
                JumpToLatestDock(
                    pill: JumpToLatestPill(
                        unseenCount: follow.unseenCount, keys: follow.showsKeys ? TailFollowLogic.pillKeys : nil,
                        onJump: jumpToLatest))
                    .arrives(.jumpPill)
            }
        }
    }

    /// Where the list holds on when its content changes size: the bottom while following,
    /// nothing otherwise. A reading user's row is held by the row-named `ScrollPosition`,
    /// which wins over this anchor.
    static func sizeChangeAnchor(isFollowing: Bool) -> UnitPoint? {
        isFollowing ? .bottom : nil
    }

    func row(_ row: TimelineRow) -> TimelineRowView {
        TimelineRowView(
            row: row, agentName: agentName, attachments: attachments, expansion: expansion, onToggleStrip: onToggleStrip,
            userRowActions: localIds.contains(row.id) ? nil : userRowActions, author: authors[row.id])
    }

    /// The row as drawn: an echo still pending is drawn as its pending bubble.
    @ViewBuilder func content(_ row: TimelineRow) -> some View {
        if let chip = Self.echoChip(of: row, in: pending, localIds: localIds) {
            PendingInputBubble(chip: chip, agentName: agentName, actions: pendingActions)
        } else {
            self.row(row).equatable()
        }
    }

    /// The pending chip whose echo `row` is; a row the host sent is never drawn as one.
    static func echoChip(of row: TimelineRow, in pending: [PendingChip], localIds: Set<String>) -> PendingChip? {
        guard case .user(let id, _, _) = row, localIds.contains(id) else { return nil }
        return pending.first { $0.input.itemId == id }
    }

    /// The chips with no echo (their conversation is not held, or the echo went).
    static func unechoed(_ pending: [PendingChip], localIds: Set<String>) -> [PendingChip] {
        pending.filter { !localIds.contains($0.input.itemId) }
    }

    /// The row, with the turn cursor's accent hairline on its leading edge.
    func markedRow(_ row: TimelineRow) -> some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            content(row)
            if let rewind, rewind.request.itemId == row.id {
                RewindConfirmBar(request: rewind.request, onConfirm: rewind.confirm, onCancel: rewind.cancel)
            }
        }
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

    /// The list's width, for the next hold (`Seen.heldWidth`).
    func widthChanged(_ width: CGFloat) {
        seen.width = width
    }

    func phaseChanged(_ old: ScrollPhase, _ new: ScrollPhase) {
        phase = new
    }

    /// A fresh list starts at its newest row (`defaultScrollAnchor`), and the follower
    /// agrees: a session left while reading history opens at the bottom with no stale pill.
    /// With the turn cursor on a row, the list goes back to that row instead, and still
    /// reads history.
    func appeared() {
        if cursorId != nil {
            cursorMoved()
        } else if !follow.isFollowing {
            follow.onJumpToLatest()
        }
    }

    func rowsChanged(_ old: TailFollowLogic.Ends, _ new: TailFollowLogic.Ends) {
        seen.ends = new
    }

    /// The list's real follow-tail path: report crossing the follow line, and scroll as
    /// `TailFollower` says (`TailFollowLogic.react`).
    func geometryChanged(_ old: ListMetrics, _ new: ListMetrics) {
        probe?.noteScroll()
        seen.distanceFromBottom = new.distanceFromBottom
        apply(TailFollowLogic.react(
            old: old, new: new, follower: follow.follower, userScrolling: TailFollowLogic.isUserDriven(phase)))
    }

    func apply(_ reaction: ListReaction) {
        if let distance = reaction.report {
            follow.onScroll(distance, TailFollowLogic.isUserDriven(phase))
        }
        switch reaction.scroll {
        case .followToBottom:
            position.scrollTo(edge: .bottom)
        case .offsetWithoutAnimation, .none:
            // Rows above moved the offset with them in the same layout pass: the list's
            // `ScrollPosition` names a row, which stays where it is. Nothing animates.
            break
        }
    }

    /// Following again by a key (End, ⌘↓) or a send, not by the user's own scroll: back to
    /// the newest row, unless the list already sits within the follow line.
    func followingChanged(_ old: Bool, _ new: Bool) {
        if TailFollowLogic.scrollsOnRearm(isFollowing: new, phase: phase, distanceFromBottom: seen.distanceFromBottom) {
            position.scrollTo(edge: .bottom)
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
///
/// Equal to another row view when everything it draws from is equal (`Face`). The two
/// callbacks are compared only by whether they are there: a list passes the same ones to
/// every row for as long as it shows a session.
struct TimelineRowView: View, Equatable {
    /// What the row draws from, as values. Only what this row uses: a strip's expansion
    /// for a tool row, the sent attachments for a user row.
    struct Face: Equatable, Sendable {
        let row: TimelineRow
        let agentName: String
        let attachments: [String: ComposerAttachment]
        let isExpanded: Bool
        let highlightsFailures: Bool
        let hasToggle: Bool
        let hasUserActions: Bool
        /// Who sent a user message the user did not type; nil for the user's own.
        var author: MessageAuthor?
    }

    let face: Face
    let onToggleStrip: ((String) -> Void)?
    let userRowActions: UserRowActions?

    var row: TimelineRow { face.row }
    var agentName: String { face.agentName }

    init(
        row: TimelineRow, agentName: String = "Claude", attachments: [String: ComposerAttachment] = [:],
        expansion: StripExpansion = .collapsed, onToggleStrip: ((String) -> Void)? = nil, userRowActions: UserRowActions? = nil,
        author: MessageAuthor? = nil
    ) {
        face = Self.face(
            row, agentName: agentName, attachments: attachments, expansion: expansion,
            hasToggle: onToggleStrip != nil, hasUserActions: userRowActions != nil, author: author)
        self.onToggleStrip = onToggleStrip
        self.userRowActions = userRowActions
    }

    static func face(
        _ row: TimelineRow, agentName: String, attachments: [String: ComposerAttachment], expansion: StripExpansion,
        hasToggle: Bool, hasUserActions: Bool, author: MessageAuthor? = nil
    ) -> Face {
        switch row {
        case .user:
            Face(
                row: row, agentName: agentName, attachments: attachments, isExpanded: false, highlightsFailures: false,
                hasToggle: false, hasUserActions: hasUserActions, author: author)
        case .tools(let id, _):
            Face(
                row: row, agentName: agentName, attachments: [:], isExpanded: expansion.isExpanded(id),
                highlightsFailures: !expansion.expandsByDefault, hasToggle: hasToggle, hasUserActions: false)
        case .assistant, .notice:
            Face(
                row: row, agentName: agentName, attachments: [:], isExpanded: false, highlightsFailures: false,
                hasToggle: false, hasUserActions: false)
        }
    }

    nonisolated static func == (lhs: TimelineRowView, rhs: TimelineRowView) -> Bool {
        lhs.face == rhs.face
    }

    @Environment(\.renderProbe) private var probe

    var body: some View {
        let _ = probe?.note(.timelineRow)
        switch row {
        case .user(let id, let at, let text):
            if let userRowActions {
                UserBubble(text: text, at: at, known: face.attachments, author: face.author)
                    .contextMenu { UserRowMenu(itemId: id, actions: userRowActions) }
            } else {
                UserBubble(text: text, at: at, known: face.attachments, author: face.author)
            }
        case .assistant(let id, let at, let text):
            VStack(alignment: .leading, spacing: Metrics.sm) {
                AssistantBubble(text: text, at: at, agentName: face.agentName, rowId: id)
                SettledMentions(text: text)
            }
        case .tools(_, let calls):
            if let call = calls.first, let question = call.question {
                QuestionExchangeView(call: call, question: question, agentName: face.agentName)
            } else {
                ToolStepsView(
                    calls: calls, isExpanded: face.isExpanded, highlightsFailures: face.highlightsFailures, onToggle: toggle)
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

/// The artifact chips under a reply, for its text once it has held still: while the reply
/// streams, the chips stay those of the last text that rested for `delay`, so the mentions
/// are not searched again on every update. The first text is shown at once.
struct SettledMentions: View {
    static let defaultDelay: Duration = .milliseconds(300)

    let text: String
    var delay = SettledMentions.defaultDelay
    @State private var settled: String

    init(text: String, delay: Duration = SettledMentions.defaultDelay) {
        self.text = text
        self.delay = delay
        _settled = State(initialValue: text)
    }

    var body: some View {
        MentionedArtifactChips(text: settled)
            .task(id: text, settle)
    }

    @Sendable func settle() async {
        if let text = await Self.rested(text, for: delay) {
            settled = text
        }
    }

    /// `text` after `delay`, or nil when the wait was cancelled (newer text came).
    nonisolated static func rested(_ text: String, for delay: Duration) async -> String? {
        (try? await Task.sleep(for: delay)) == nil ? nil : text
    }
}


/// What a user message's menu does, each with the message's item id.
struct UserRowActions {
    let rewindFiles: (String) -> Void
    let fork: (String) -> Void
    let rewindConversation: (String) -> Void
}

/// A user message's menu: Rewind files to here (a dry run first), Fork from here, and
/// Rewind conversation to here.
struct UserRowMenu: View {
    static let rewindFilesTitle = "Rewind files to here"
    static let forkTitle = "Fork from here"
    static let rewindConversationTitle = "Rewind conversation to here"

    let itemId: String
    let actions: UserRowActions

    var body: some View {
        Button(Self.rewindFilesTitle, systemImage: "clock.arrow.circlepath", action: rewindFiles)
        Button(Self.forkTitle, systemImage: "arrow.triangle.branch", action: fork)
        Button(Self.rewindConversationTitle, systemImage: "arrow.uturn.backward", action: rewindConversation)
    }

    func rewindFiles() {
        actions.rewindFiles(itemId)
    }

    func fork() {
        actions.fork(itemId)
    }

    func rewindConversation() {
        actions.rewindConversation(itemId)
    }
}

/// A rewind's question and its answers, for the list to draw under its message.
struct RewindBar {
    let request: RewindRequest
    let confirm: () -> Void
    let cancel: () -> Void
}

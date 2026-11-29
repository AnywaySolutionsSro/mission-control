import MCProtocol
import SwiftUI

/// The shown session's pending approvals, drawn after its conversation: the oldest in front
/// with every action, the rest queued behind it, oldest first. Only the front card can be
/// decided (by button, or by `y`/`n`/`a` while it has the keyboard), so a key always acts on
/// the card the user reads. A front card that has the keyboard draws the focus ring; one that
/// waits while the keyboard is elsewhere shows `ApprovalHint` above it. A plan, a form and a
/// question each get a card of their own.
struct InlineApprovals: View {
    @Bindable var model: AppModel
    let sessionId: String

    private var cards: [DecisionCardModel] { model.sessionDecisions(for: sessionId) }

    var body: some View {
        let cards = cards
        VStack(alignment: .leading, spacing: Metrics.sm) {
            if let front = cards.first {
                if model.showsApprovalHint(for: front.id) {
                    ApprovalHint()
                }
                // Each card is its own view: the next one arrives as the answered one resolves.
                frontCard(front, position: cards.count > 1 ? (1, cards.count) : nil)
                    .id(front.id)
                    .arrivesAsCard()
                    .focusRing(
                        model.isApprovalFocused(front.id),
                        shape: RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous))
                ForEach(cards.dropFirst()) { card in
                    QueuedApprovalRow(model: model, card: card)
                        .arrivesAsCard()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityRotor("Approvals", entries: cards, entryLabel: \.headline)
    }

    /// The front card, drawn for what it asks: a question, a plan, a form, or a tool call.
    /// A plan or form card is keyed by its decision, so what was typed never carries over.
    @ViewBuilder private func frontCard(_ front: DecisionCardModel, position: (index: Int, count: Int)?) -> some View {
        let isReplying = model.isReplying && model.selection.decisionId == front.id
        if let question = front.question {
            QuestionCardView(model: model, card: front, question: question, position: position)
        } else if let plan = model.planCard(for: front.id) {
            PlanApprovalCard(model: model, card: front, plan: plan, position: position, isReplying: isReplying)
                .id(front.id)
        } else if let form = model.formCard(for: front.id) {
            FormCard(model: model, card: front, form: form, position: position)
                .id(front.id)
        } else {
            InlineApprovalCard(
                model: model, card: front, position: position, isReplying: isReplying,
                showsKeys: model.isApprovalFocused(front.id))
        }
    }

    /// What VoiceOver hears when an approval arrives (the model announces it: politely
    /// while the user types, `AppModel+Focus`).
    static func announcement(for agent: AgentKind) -> String {
        AgentBadge.style(for: agent).label + " needs approval"
    }
}

/// One pending approval, compact and flat: "Needs you · 40s", the headline, the exact
/// command (hidden characters shown as tokens, bounded), then Deny / Approve / Reply.
///
/// Approve follows the inbox rule exactly (`AppModel.canApprove`): a card whose well hides
/// anything offers "Open full command" first, and a request the host cut is never approvable
/// here. Every untrusted string is pre-sanitized in `card` and drawn with `Text(verbatim:)`.
/// It spans the reading column, as wide as the composer under it.
struct InlineApprovalCard: View {
    @Bindable var model: AppModel
    let card: DecisionCardModel
    /// "1 of 3" when more approvals wait behind this one.
    let position: (index: Int, count: Int)?
    let isReplying: Bool
    /// The card has the keyboard: its buttons show the keys that act on it. Without it the
    /// keys do nothing, so no key is drawn.
    var showsKeys = false

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous)
    }

    /// The catalog's key for `intent`, while the card has the keyboard.
    func key(_ intent: KeyIntent) -> String? {
        showsKeys ? ShortcutCatalog.hint(for: intent) : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm + 2) {
            header
            Text(verbatim: card.headline)
                .font(Typography.title)
                .foregroundStyle(Palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            if model.isShowingFullDetail(card.id) {
                FullDetailWell(detail: card.fullDetail, hostTruncated: card.hostTruncated)
            } else {
                CommandWell(detail: card.detail, showsPrompt: card.showsPrompt, hostTruncated: card.hostTruncated)
            }
            DecisionNotesRow(notes: card.notes)
            if isReplying {
                ReplyField(model: model, agent: model.agent(ofSession: card.sessionId))
            }
            actions
        }
        .padding(Metrics.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .flatLayer(shape, fill: Layers.waitingFill, stroke: Palette.signal.opacity(0.35))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: Self.accessibilityLabel(for: card)))
        .accessibilityActions { accessibilityActions }
    }

    static func accessibilityLabel(for card: DecisionCardModel) -> String {
        "Approval needed: " + card.headline
    }

    static func waitingText(since: Date, now: Date) -> String {
        "Needs you · " + Age.format(from: since, to: now)
    }

    static func positionText(_ position: (index: Int, count: Int)) -> String {
        "\(position.index) of \(position.count)"
    }

    private var header: some View {
        HStack(spacing: Metrics.sm) {
            Text(verbatim: Self.waitingText(since: card.createdAt, now: model.now))
                .font(Typography.small.weight(.semibold))
                .foregroundStyle(Palette.warning)
            Spacer(minLength: Metrics.sm)
            Text(verbatim: card.toolLabel)
                .font(Typography.chip)
                .tracking(Typography.chipTracking)
                .foregroundStyle(Palette.textTertiary)
            if let position {
                Chip(text: Self.positionText(position), tone: .signal, symbol: "square.stack")
            }
        }
        .lineLimit(1)
    }

    private var actions: some View {
        HStack(spacing: Metrics.sm + 2) {
            Group {
                Button(action: deny) { PillLabel(title: "Deny", symbol: "xmark", key: key(.approvalDeny)) }
                    .buttonStyle(PillStyle(kind: .deny))
                approveOrOpen
                Button(action: reply) { PillLabel(title: "Reply", symbol: nil, key: key(.reply)) }
                    .buttonStyle(PillStyle(kind: .quiet))
            }
            .disabled(!model.canDecide)
            ApprovalOfflineChip(
                canDecide: model.canDecide, isQueueing: model.isQueueing,
                needsConnection: model.canApprove(card) && model.offersSessionScope(card.id) ? ScopeControl.offlineNote : nil)
            Spacer(minLength: 0)
        }
    }

    /// The inbox's rule, unchanged: Approve only for what the user can see in full. When
    /// the agent offered it, Approve becomes the scope control.
    @ViewBuilder private var approveOrOpen: some View {
        if model.canApprove(card), model.offersSessionScope(card.id) {
            ScopeControl(approveOnce: approve, approveForSession: approveForSession, showsKeys: showsKeys)
        } else if model.canApprove(card) {
            Button(action: approve) { PillLabel(title: "Approve", symbol: "checkmark", key: key(.approvalAllow)) }
                .buttonStyle(PillStyle(kind: .approve))
        } else if !card.hostTruncated {
            Button(action: openFullCommand) { PillLabel(title: "Open full command", symbol: "text.magnifyingglass", key: nil) }
                .buttonStyle(PillStyle(kind: .primary))
        }
    }

    @ViewBuilder private var accessibilityActions: some View {
        if model.canDecide {
            if model.canApprove(card) {
                Button("Approve", action: approve)
                if model.offersSessionScope(card.id) {
                    Button(ScopeControl.sessionTitle, action: approveForSession)
                }
            } else if !card.hostTruncated {
                Button("Open full command", action: openFullCommand)
            }
            Button("Deny", action: deny)
            Button("Reply", action: reply)
        }
    }

    func approve() {
        model.decide(id: card.id, verdict: .allow)
    }

    func approveForSession() {
        model.approveForSession(id: card.id)
    }

    func deny() {
        model.decide(id: card.id, verdict: .deny)
    }

    func openFullCommand() {
        model.select(decision: card.id)
        model.openFullDetail(id: card.id)
    }

    func reply() {
        model.select(decision: card.id)
        model.beginReply()
    }
}

/// An approval waiting behind the front card: what it is and how long it has waited. It has
/// no actions; it moves to the front once the ones before it are decided.
struct QueuedApprovalRow: View {
    let model: AppModel
    let card: DecisionCardModel

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
    }

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Text(verbatim: "Then")
                .font(Typography.small.weight(.semibold))
                .foregroundStyle(Palette.textTertiary)
            Text(verbatim: card.headline)
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: Metrics.sm)
            Text(verbatim: Age.format(from: card.createdAt, to: model.now))
                .font(Typography.numeric)
                .foregroundStyle(Palette.warning)
        }
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.sm)
        .flatLayer(shape, fill: Layers.waitingFill, stroke: Palette.signal.opacity(0.2))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: Self.accessibilityLabel(for: card)))
    }

    static func accessibilityLabel(for card: DecisionCardModel) -> String {
        "Queued approval: " + card.headline
    }
}

/// The offline chip of a card some of whose actions are refused while the link is coming
/// back: it says they need a connection instead of promising to send them later.
struct ApprovalOfflineChip: View {
    let canDecide: Bool
    let isQueueing: Bool
    /// What needs a connection, said while reconnecting; nil when every action queues.
    let needsConnection: String?

    var body: some View {
        if canDecide, isQueueing, let needsConnection {
            // The actions keep their room; a narrow card cuts the note instead.
            Chip(text: needsConnection, tone: .neutral, symbol: "wifi.exclamationmark")
                .lineLimit(1)
                .layoutPriority(-1)
                .help(needsConnection)
        } else {
            OfflineDecisionChip(canDecide: canDecide, isQueueing: isQueueing)
        }
    }
}

/// "This time" / "For this session": Approve, split in two when the agent offered to remember
/// the answer for the rest of the session (Codex `acceptForSession`, Claude a session-scoped
/// suggestion). Nothing here writes a rule anywhere but in the running session.
struct ScopeControl: View {
    let approveOnce: () -> Void
    let approveForSession: () -> Void
    /// Draws the keys (`y` this time, `a` for the session): only where they work.
    var showsKeys = true

    static let onceTitle = "Approve this time"
    static let sessionTitle = "Approve for this session"
    static let offlineNote = "reconnecting · “for this session” needs a connection"
    /// The keys' meanings, for the hints: `y` this time, `a` for the session.
    static let onceIntent = ApprovalIntent.allow
    static let sessionIntent = ApprovalIntent.allowForSession

    static func key(_ intent: KeyIntent, shown: Bool) -> String? {
        shown ? ShortcutCatalog.hint(for: intent) : nil
    }

    var body: some View {
        HStack(spacing: Metrics.xs) {
            Button(action: approveOnce) {
                PillLabel(title: Self.onceTitle, symbol: "checkmark", key: Self.key(.approvalAllow, shown: showsKeys))
            }
            .buttonStyle(PillStyle(kind: .approve))
            Button(action: approveForSession) {
                PillLabel(
                    title: Self.sessionTitle, symbol: "checkmark.circle",
                    key: Self.key(.approvalAllowForSession, shown: showsKeys))
            }
            .buttonStyle(PillStyle(kind: .outline))
        }
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "Approval scope"))
    }
}

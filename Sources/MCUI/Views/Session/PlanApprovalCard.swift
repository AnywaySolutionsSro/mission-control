import MCProtocol
import SwiftUI

/// The plan an agent asks to have approved before it leaves plan mode: "Plan · 40s", the
/// plan rendered as Markdown (links inert, `PlanCardModel`), then Approve, Approve and
/// accept edits, and Keep planning, which opens the note field (Return sends the note
/// and the agent plans on).
///
/// Approve follows the safety rule of every card: it is offered only once the whole plan was
/// on screen. A plan the card cannot render in full offers "Open full plan" first, and one
/// the host cut (or too long even for that) can only be sent back. Every untrusted string is
/// pre-sanitized and drawn with `Text(verbatim:)` or through the inert renderer.
struct PlanApprovalCard: View {
    @Bindable var model: AppModel
    let card: DecisionCardModel
    let plan: PlanCardModel
    /// "1 of 3" when more approvals wait behind this one.
    var position: (index: Int, count: Int)?
    var isReplying = false
    /// Whether this card's window is the key window: the plan counts as seen only there.
    @Environment(\.controlActiveState) private var activeState

    /// What each action does, for the key hints (`ApprovalIntent.key`). Approve and accept
    /// edits has no key of its own.
    static let approveIntent = ApprovalIntent.allow
    static let keepPlanningIntent = ApprovalIntent.deny

    static let notePlaceholder = "What should the plan change?"
    static let offlineNote = "reconnecting · approve once connected"

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm + 2) {
            header
            Text(verbatim: card.headline)
                .font(Typography.title)
                .foregroundStyle(Palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            planBody
            if isReplying {
                ReplyField(model: model, agent: model.agent(ofSession: card.sessionId), placeholder: Self.notePlaceholder)
            }
            actions
        }
        .padding(Metrics.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .flatLayer(shape, fill: Layers.panel, stroke: Palette.accent.opacity(0.45))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: Self.accessibilityLabel(for: card)))
        .accessibilityActions { accessibilityActions }
        .onAppear(perform: noteShownIfVisible)
        .onChange(of: activeState, noteShownIfVisible)
        // A record the agent changed under the card loses its seen mark (even when the plan
        // text is the same): the card, still on screen, marks it again.
        .onChange(of: model.isShowingFullDetail(card.id), noteShownIfVisible)
    }

    static func accessibilityLabel(for card: DecisionCardModel) -> String {
        "Plan to approve: " + card.headline
    }

    static func waitingText(since: Date, now: Date) -> String {
        "Plan · " + Age.format(from: since, to: now)
    }

    private var header: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: "list.bullet.clipboard")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Palette.accent)
            Text(verbatim: Self.waitingText(since: card.createdAt, now: model.now))
                .font(Typography.small.weight(.semibold))
                .foregroundStyle(Palette.textSecondary)
            Spacer(minLength: Metrics.sm)
            if let position {
                Chip(text: InlineApprovalCard.positionText(position), tone: .neutral, symbol: "square.stack")
            }
        }
        .lineLimit(1)
    }

    /// The rendered plan, or its source once opened when the rendering cannot show it all.
    @ViewBuilder private var planBody: some View {
        if !plan.rendersInFull, model.isShowingFullDetail(card.id) {
            FullDetailWell(detail: plan.source, hostTruncated: card.hostTruncated)
        } else {
            // As tall as the plan, scrolling only past the opened well's height.
            ViewThatFits(in: .vertical) {
                rendered
                ScrollView(.vertical) { rendered }
                    .scrollIndicators(.visible)
                    .frame(maxHeight: Metrics.fullDetailHeight)
            }
            .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous)
                    .strokeBorder(Palette.stroke, lineWidth: 1))
            if card.hostTruncated {
                WellChips(detail: plan.source, hostTruncated: true)
            }
        }
    }

    private var rendered: some View {
        MarkdownBlocksView(blocks: plan.blocks)
            .padding(Metrics.md)
    }

    private var actions: some View {
        HStack(spacing: Metrics.sm + 2) {
            Group {
                approveOrOpen
                Button(action: keepPlanning) { PillLabel(title: "Keep planning", symbol: "pencil", key: nil) }
                    .buttonStyle(PillStyle(kind: .quiet))
            }
            .disabled(!model.canDecide)
            ApprovalOfflineChip(canDecide: model.canDecide, isQueueing: model.isQueueing, needsConnection: model.canApprove(id: card.id) ? Self.offlineNote : nil)
            Spacer(minLength: 0)
        }
    }

    /// `y` put the keyboard on Approve: it draws the ring and the key that confirms.
    private var isArmed: Bool { model.isPlanArmed(card.id) }

    /// The key on Approve: Return once `y` put the keyboard there, none before.
    static func approveKey(armed: Bool) -> String? {
        armed ? ShortcutCatalog.hint(for: .confirm) : nil
    }

    @ViewBuilder private var approveOrOpen: some View {
        if model.canApprove(id: card.id) {
            Button(action: approve) { PillLabel(title: "Approve", symbol: "checkmark", key: Self.approveKey(armed: isArmed)) }
                .buttonStyle(PillStyle(kind: .approve))
                .focusRing(isArmed, shape: Capsule())
            Button(action: approveAcceptingEdits) {
                PillLabel(title: "Approve and accept edits", symbol: "pencil.and.list.clipboard", key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
        } else if !card.hostTruncated, !plan.rendersInFull, !model.isShowingFullDetail(card.id) {
            Button(action: openFullPlan) { PillLabel(title: "Open full plan", symbol: "text.magnifyingglass", key: nil) }
                .buttonStyle(PillStyle(kind: .primary))
        }
    }

    @ViewBuilder private var accessibilityActions: some View {
        if model.canDecide {
            if model.canApprove(id: card.id) {
                Button("Approve", action: approve)
                Button("Approve and accept edits", action: approveAcceptingEdits)
            }
            Button("Keep planning", action: keepPlanning)
        }
    }

    /// The plan counts as seen only while the card is on screen in the key window: a card
    /// mounted in a background or hidden window shows nobody anything.
    static func isSeen(in state: ControlActiveState) -> Bool {
        state == .key
    }

    func noteShownIfVisible() {
        noteShown(in: activeState)
    }

    func noteShown(in state: ControlActiveState) {
        guard Self.isSeen(in: state) else { return }
        model.notePlanShown(id: card.id)
    }

    func approve() {
        model.approvePlan(id: card.id, acceptingEdits: false)
    }

    func approveAcceptingEdits() {
        model.approvePlan(id: card.id, acceptingEdits: true)
    }

    func openFullPlan() {
        model.select(decision: card.id)
        model.openFullDetail(id: card.id)
    }

    /// Opens the note field: the note is what the agent plans on with.
    func keepPlanning() {
        model.select(decision: card.id)
        model.beginReply()
    }
}

import MCProtocol
import SwiftUI

/// One pending decision: what, where, the exact command, and big approve/deny targets.
///
/// Every untrusted string arrives pre-sanitized in `card` and is drawn with
/// `Text(verbatim:)`, so nothing is parsed as Markdown.
struct DecisionCard: View {
    @Bindable var model: AppModel
    let card: DecisionCardModel
    let isSelected: Bool
    let isReplying: Bool
    let canDecide: Bool
    /// False on a supervisor's review card (spec §8.5): Approve is once only, with no
    /// "for this session", and a tap selects the request as once only for the keys too.
    var allowsSessionScope = true

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm + 2) {
            meta
            VStack(alignment: .leading, spacing: Metrics.xs) {
                Text(verbatim: card.headline)
                    .font(Typography.headline)
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: card.summary)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
            }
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
        .padding(Metrics.cardPadding)
        .padding(.leading, Metrics.xs)
        .background(isSelected ? Palette.surfaceHover : Palette.surface, in: shape)
        .overlay(alignment: .leading) { accent }
        .overlay(shape.strokeBorder(isSelected ? Palette.signal.opacity(0.75) : Palette.stroke, lineWidth: 1))
        .shadow(color: isSelected ? Palette.signalGlow : .clear, radius: Metrics.glowRadius)
        .contentShape(shape)
        .onTapGesture(perform: select)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: card.headline))
    }

    private var meta: some View {
        HStack(spacing: Metrics.sm) {
            WaitingChip(model: model, since: card.createdAt)
            ProjectBadge(
                logos: model.logos, projectPath: model.projectPath(ofSession: card.sessionId), name: card.projectName,
                size: 16)
            Text(verbatim: card.projectName)
                .font(Typography.bodyEmphasis)
                .foregroundStyle(Palette.textPrimary)
            Text(verbatim: "·").foregroundStyle(Palette.textTertiary)
            Text(verbatim: card.sessionName)
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textSecondary)
            Spacer(minLength: Metrics.sm)
            Text(verbatim: card.toolLabel)
                .font(Typography.chip)
                .tracking(Typography.chipTracking)
                .foregroundStyle(Palette.textTertiary)
        }
        .lineLimit(1)
    }

    private var accent: some View {
        Capsule()
            .fill(Palette.signal.opacity(isSelected ? 1 : 0.45))
            .frame(width: Metrics.accentWidth)
            .padding(.vertical, Metrics.cardPadding + Metrics.xs)
    }

    /// The catalog's key for `intent`, on the selected card only: the keys act on that one.
    func key(_ intent: KeyIntent) -> String? {
        isSelected ? ShortcutCatalog.hint(for: intent) : nil
    }

    private var actions: some View {
        HStack(spacing: Metrics.sm + 2) {
            Group {
                approveOrOpen
                Button(action: deny) { PillLabel(title: "Deny", symbol: "xmark", key: key(.approvalDeny)) }
                    .buttonStyle(PillStyle(kind: .deny))
                Button(action: reply) { PillLabel(title: "Reply", symbol: nil, key: key(.reply)) }
                    .buttonStyle(PillStyle(kind: .quiet))
            }
            .disabled(!canDecide)
            // The actions never squeeze; the offline note gives way instead.
            .fixedSize()
            ApprovalOfflineChip(canDecide: canDecide, isQueueing: model.isQueueing, needsConnection: offlineNote)
            Spacer(minLength: Metrics.sm)
            Button(action: openLiveView) { PillLabel(title: "Open live view", symbol: "macwindow", key: nil) }
                .buttonStyle(PillStyle(kind: .quiet))
        }
    }

    /// Approve only for what the user can see in full; otherwise "Open full command", or
    /// nothing when even that cannot show it all (the host cut it). A plan or a form is
    /// reviewed on its own card in the session, never approved from here; Approve splits
    /// into the scope control where the agent offered "for this session".
    @ViewBuilder private var approveOrOpen: some View {
        if model.requiresTheCard(card.id) {
            Button(action: openLiveView) { PillLabel(title: Self.reviewTitle, symbol: "text.viewfinder", key: nil) }
                .buttonStyle(PillStyle(kind: .primary))
        } else if model.canApprove(card), offersSessionScope {
            ScopeControl(approveOnce: approve, approveForSession: approveForSession, showsKeys: isSelected)
        } else if model.canApprove(card) {
            Button(action: approve) { PillLabel(title: approveTitle, symbol: "checkmark", key: key(.approvalAllow)) }
                .buttonStyle(PillStyle(kind: .approve))
        } else if !card.hostTruncated {
            Button(action: openFullCommand) { PillLabel(title: "Open full command", symbol: "text.magnifyingglass", key: nil) }
                .buttonStyle(PillStyle(kind: .primary))
        }
    }

    static let reviewTitle = "Review in session"

    /// Plans, forms and session-wide approvals are not queued while reconnecting.
    private var offlineNote: String? {
        guard model.canApprove(card) else { return nil }
        if model.requiresTheCard(card.id) { return PlanApprovalCard.offlineNote }
        return offersSessionScope ? ScopeControl.offlineNote : nil
    }

    /// "Approve this time" on a once-only card whose agent offered the session, so the
    /// choice not given is named; "Approve" otherwise.
    var approveTitle: String {
        let offered = model.pending.first { $0.id == card.id }?.offersSessionScope == true
        return !allowsSessionScope && offered ? ScopeControl.onceTitle : "Approve"
    }

    /// "For this session" is drawn: the agent offered it and this card allows it.
    var offersSessionScope: Bool {
        allowsSessionScope && model.offersSessionScope(card.id)
    }

    func select() {
        model.select(decision: card.id, onceOnly: !allowsSessionScope)
    }

    func approveForSession() {
        model.approveForSession(id: card.id)
    }

    func openFullCommand() {
        select()
        model.openFullDetail(id: card.id)
    }

    func approve() {
        model.decide(id: card.id, verdict: .allow)
    }

    func deny() {
        model.decide(id: card.id, verdict: .deny)
    }

    /// The Inbox's reply on the card the keys act on; on a once-only (review) card, a reply
    /// on this card's own request.
    func reply() {
        guard allowsSessionScope else { return model.beginReply(onReviewOf: card.id) }
        select()
        model.beginReply()
    }

    func openLiveView() {
        model.openLiveView(sessionId: card.sessionId)
    }
}

/// The recessed SF Mono well holding the exact command or path.
struct CommandWell: View {
    let detail: RevealedText
    let showsPrompt: Bool
    let hostTruncated: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
                if showsPrompt {
                    Text(verbatim: "$").foregroundStyle(Palette.textTertiary)
                }
                Text(verbatim: detail.text)
                    .foregroundStyle(Palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
            }
            .font(Typography.mono)
            WellChips(detail: detail, hostTruncated: hostTruncated)
        }
        .modifier(WellStyle())
    }
}

/// The opened well: every line of the detail, scrollable, nothing hidden.
struct FullDetailWell: View {
    let detail: RevealedText
    let hostTruncated: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            // Wrapped, never scrolled sideways: nothing can sit off to the right.
            ScrollView(.vertical) {
                Text(verbatim: detail.text)
                    .font(Typography.mono)
                    .foregroundStyle(Palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.visible)
            .frame(maxHeight: Metrics.fullDetailHeight)
            WellChips(detail: detail, hostTruncated: hostTruncated)
        }
        .modifier(WellStyle())
    }
}

/// Why a well may not show everything: hidden characters, a cut, a host-cut detail.
struct WellChips: View {
    let detail: RevealedText
    let hostTruncated: Bool

    var body: some View {
        if detail.hadHiddenCharacters || detail.truncated || hostTruncated {
            HStack(spacing: Metrics.sm) {
                if detail.hadHiddenCharacters {
                    Chip(text: "hidden characters", tone: .danger, symbol: "eye.trianglebadge.exclamationmark")
                }
                if hostTruncated {
                    Chip(text: "too long to review here · answer in the terminal", tone: .danger, symbol: "scissors")
                } else if detail.truncated {
                    Chip(text: "truncated", tone: .neutral, symbol: "scissors")
                }
            }
        }
    }
}

private struct WellStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, Metrics.md + 2)
            .padding(.vertical, Metrics.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous)
                    .strokeBorder(Palette.stroke, lineWidth: 1)
            )
    }
}

/// Inline reply: denies the request with a message telling the session's agent what to do instead.
struct ReplyField: View {
    @Bindable var model: AppModel
    let agent: AgentKind
    /// The field's own prompt; nil for "Tell <agent> what to do instead".
    var placeholder: String?
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: "arrowshape.turn.up.left")
                .foregroundStyle(Palette.textTertiary)
            TextField(placeholder ?? Self.placeholder(for: agent), text: $model.replyDraft)
                .textFieldStyle(.plain)
                .font(Typography.body)
                .focused($focused)
                .onChange(of: focused, reportFocus)
                .onDisappear(perform: endEditing)
                .onSubmit(model.submitReply)
            KeyCap(label: "↩")
            Text("send").font(Typography.small).foregroundStyle(Palette.textTertiary)
            KeyCap(label: "esc")
            Text("cancel").font(Typography.small).foregroundStyle(Palette.textTertiary)
        }
        .padding(.horizontal, Metrics.md)
        .frame(height: Metrics.pillHeight + 4)
        .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous)
                .strokeBorder(Palette.accent.opacity(0.55), lineWidth: 1.5)
        )
        .onAppear(perform: focus)
    }

    /// "Tell Codex what to do instead".
    static func placeholder(for agent: AgentKind) -> String {
        "Tell \(AgentBadge.name(for: agent)) what to do instead"
    }

    func focus() {
        focused = true
    }

    func reportFocus() {
        model.setEditing(.reply, focused)
    }

    func endEditing() {
        model.setEditing(.reply, false)
    }
}

import MCProtocol
import SwiftUI

/// Where a message's cards are drawn: a project's thread, or the supervisor panel.
public enum CardSurface: Sendable {
    case project, panel
}

/// One of the v2 proposal cards.
enum ActionCardKind: Hashable {
    case gitAction, note, sessionControl, decisionReview, hookTest, configChange, grant
}

/// The v2 proposal cards of one supervisor message (spec §8). The panel shows session
/// control, decision review and the doctor's hook test and config change only (and v1's
/// clean-up, drawn by the panel itself); a project's thread shows the first four. The
/// doctor's cards come from the doctor, which only the panel runs.
struct ThreadActionCards: View {
    let model: AppModel
    let messageId: UUID
    let proposals: ActionProposals
    let surface: CardSurface

    /// The cards to draw, in order; empty when the message proposes none of them here.
    static func kinds(_ proposals: ActionProposals, surface: CardSurface) -> [ActionCardKind] {
        var kinds: [ActionCardKind] = []
        if surface == .project, proposals.gitAction != nil {
            kinds.append(.gitAction)
        }
        if surface == .project, proposals.note != nil {
            kinds.append(.note)
        }
        if surface == .project, proposals.grant != nil {
            kinds.append(.grant)
        }
        if proposals.sessionControl != nil {
            kinds.append(.sessionControl)
        }
        if proposals.decisionReview != nil {
            kinds.append(.decisionReview)
        }
        if surface == .panel, proposals.hookTest != nil {
            kinds.append(.hookTest)
        }
        if surface == .panel, proposals.configChange != nil {
            kinds.append(.configChange)
        }
        return kinds
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            ForEach(Self.kinds(proposals, surface: surface), id: \.self, content: card)
        }
    }

    @ViewBuilder private func card(_ kind: ActionCardKind) -> some View {
        switch kind {
        case .gitAction:
            proposals.gitAction.map { GitActionCard(model: model, messageId: messageId, proposal: $0) }
        case .note:
            proposals.note.map { NoteCard(model: model, messageId: messageId, proposal: $0) }
        case .sessionControl:
            proposals.sessionControl.map { SessionControlCard(model: model, messageId: messageId, proposal: $0) }
        case .decisionReview:
            proposals.decisionReview.map { DecisionReviewCard(model: model, proposal: $0) }
        case .hookTest:
            proposals.hookTest.map { HookTestCard(model: model, messageId: messageId, proposal: $0) }
        case .configChange:
            proposals.configChange.map { ConfigChangeCard(model: model, messageId: messageId, proposal: $0) }
        case .grant:
            proposals.grant.map { GrantProposalCard(model: model, draft: $0) }
        }
    }
}

/// The frame every proposal card shares (`ConfirmationCards.swift`): the content on a flat
/// layer with the accent stroke.
struct ActionCardFrame<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm + 2) {
            content
        }
        .padding(Metrics.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous), stroke: Palette.accent.opacity(0.35))
    }
}

/// Where the button will be, on a card this build cannot act on yet (spec §8.6).
struct InertCardLine: View {
    var body: some View {
        Label("Open this in a newer Octopod", systemImage: "arrow.up.circle")
            .font(Typography.small)
            .foregroundStyle(Palette.textTertiary)
            .help("This version of Octopod shows this proposal but cannot act on it.")
    }
}

/// The supervisor's reason, labelled as its opinion; nothing when it gave none.
struct SupervisorOpinion: View {
    let reason: String

    var body: some View {
        if !reason.isEmpty {
            Text(verbatim: "The supervisor says: " + reason)
                .font(Typography.small)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .help("The supervisor's opinion, not a fact the app checked")
        }
    }
}

/// A fact line on a card.
struct CardFact: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .font(Typography.monoSmall)
            .foregroundStyle(Palette.textTertiary)
            .lineLimit(1)
            .truncationMode(.middle)
    }
}

/// Facts the cards look up in the client's own state, sanitized.
@MainActor
enum ActionCardFacts {
    /// The session's row (name and status) while the client lists it.
    static func session(_ id: String, in model: AppModel) -> SessionRowModel? {
        model.sessions.first { $0.id == id }.map(SessionRowModel.init)
    }
}

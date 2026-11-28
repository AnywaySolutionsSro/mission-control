import SwiftUI

/// The hero, the "Needs you" queue: decisions waiting on you (oldest first), then every
/// other session that needs you, by priority, with the session strip below.
struct InboxView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xl) {
            AreaHeader(model: model, title: "Inbox") {
                InboxSubtitle(model: model)
            }
            .padding(.horizontal, Metrics.contentInset)
            AttentionFilterBar(queue: model.attention)
                .padding(.horizontal, Metrics.contentInset)
            cards
            SessionStrip(model: model)
                .padding(.horizontal, Metrics.contentInset)
        }
        .padding(.top, Metrics.contentInset)
        .padding(.bottom, Metrics.xl)
    }

    @ViewBuilder private var cards: some View {
        let approvals = model.attention.showsApprovals ? model.cards : []
        if approvals.isEmpty && model.attention.others.isEmpty {
            if model.query.isEmpty {
                EmptyStates.allClear
            } else {
                EmptyStates.noMatches
            }
        } else {
            let selectedId = model.selectedCard?.id
            ScrollView {
                LazyVStack(spacing: Metrics.md + 2) {
                    ForEach(approvals) { card in
                        Group {
                            if let question = card.question {
                                QuestionCardView(
                                    model: model, card: card, question: question, showsSource: true,
                                    isSelected: card.id == selectedId)
                            } else {
                                DecisionCard(
                                    model: model,
                                    card: card,
                                    isSelected: card.id == selectedId,
                                    isReplying: model.isReplying && card.id == selectedId,
                                    canDecide: model.canDecide
                                )
                            }
                        }
                        .transition(Motion.cardTransition)
                    }
                    AttentionList(model: model)
                }
                .padding(.horizontal, Metrics.contentInset)
                .padding(.vertical, Metrics.xs)
                .animation(Motion.card, value: model.cardsVersion)
            }
            .scrollIndicators(.never)
        }
    }
}

/// "3 waiting on you · oldest blocked 12m", or a calm line when nothing waits.
struct InboxSubtitle: View {
    let model: AppModel

    var body: some View {
        if let oldest = model.oldestPendingDate {
            HStack(spacing: Metrics.sm) {
                Text(verbatim: "\(model.waitingCount) waiting on you")
                    .foregroundStyle(Palette.warning)
                Text(verbatim: "·").foregroundStyle(Palette.textTertiary)
                AgeText(model: model, since: oldest, prefix: "oldest blocked ")
                    .foregroundStyle(Palette.textSecondary)
            }
        } else {
            Text(verbatim: "Nothing waiting on you")
                .foregroundStyle(Palette.textSecondary)
        }
    }
}

/// The strip of session tiles under the inbox, with the key legend.
struct SessionStrip: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            HStack {
                SectionLabel(title: "Sessions")
                Spacer()
                KeyLegend()
            }
            if model.sessionRows.isEmpty {
                Text(verbatim: model.sessions.isEmpty ? "No sessions running. ⌘N starts one." : "No sessions match your search.")
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textTertiary)
                    .frame(height: Metrics.stripHeight)
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: Metrics.md) {
                        ForEach(model.sessionRows) { row in
                            SessionTile(model: model, row: row)
                        }
                    }
                }
                .scrollIndicators(.never)
                .frame(height: Metrics.stripHeight)
            }
        }
    }
}

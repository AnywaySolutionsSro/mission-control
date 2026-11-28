import MCProtocol
import SwiftUI

/// The look of each kind: icon and colour (amber waiting, red errors, green finished,
/// accent for stuck and needs-terminal).
enum AttentionStyle {
    static func symbol(_ kind: AttentionKind) -> String {
        switch kind {
        case .approval: "checkmark.shield"
        case .question: "questionmark.bubble"
        case .errored: "exclamationmark.octagon"
        case .loginRequired: "person.badge.key"
        case .limitReached: "gauge.with.dots.needle.100percent"
        case .needsTerminal: "terminal"
        case .finished: "checkmark.circle"
        case .stuck: "hourglass"
        }
    }

    static func color(_ kind: AttentionKind) -> Color {
        switch kind {
        case .approval, .question: Palette.signal
        case .errored, .loginRequired, .limitReached: Palette.danger
        case .finished: Palette.success
        case .needsTerminal, .stuck: Palette.accent
        }
    }

    static func soft(_ kind: AttentionKind) -> Color {
        switch kind {
        case .approval, .question: Palette.signalSoft
        case .errored, .loginRequired, .limitReached: Palette.dangerSoft
        case .finished: Palette.successSoft
        case .needsTerminal, .stuck: Palette.accentSoft
        }
    }
}

/// A compact, flat card for anything in the queue other than an approval: the kind's icon,
/// where, why, how long, and one action. Every string is pre-sanitized and drawn verbatim.
struct AttentionCard: View {
    let model: AppModel
    let item: AttentionItem

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
    }

    var body: some View {
        HStack(alignment: .center, spacing: Metrics.md) {
            Image(systemName: AttentionStyle.symbol(item.kind))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(AttentionStyle.color(item.kind))
                .frame(width: Metrics.xxl, height: Metrics.xxl)
                .background(AttentionStyle.soft(item.kind), in: Circle())
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                meta
                Text(verbatim: item.reason)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Metrics.sm)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
            }
            .buttonStyle(PillStyle(kind: .quiet))
            .help("Dismiss")
            .accessibilityLabel(Text(verbatim: "Dismiss"))
            Button(action: open) {
                PillLabel(title: item.action.title, symbol: item.action.symbol, key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .fixedSize()
        }
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.md)
        .background(Palette.surface, in: shape)
        .overlay(shape.strokeBorder(Palette.stroke, lineWidth: 1))
        .opacity(item.isSeen ? 0.62 : 1)
        .contentShape(shape)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: item.title + ", " + item.projectName))
    }

    private var meta: some View {
        HStack(spacing: Metrics.sm) {
            Text(verbatim: item.title.uppercased())
                .font(Typography.chip)
                .tracking(Typography.chipTracking)
                .foregroundStyle(AttentionStyle.color(item.kind))
            ProjectBadge(
                logos: model.logos, projectPath: model.projectPath(ofSession: item.sessionId), name: item.projectName,
                size: 16)
            Text(verbatim: item.projectName)
                .font(Typography.bodyEmphasis)
                .foregroundStyle(Palette.textPrimary)
            Text(verbatim: "·").foregroundStyle(Palette.textTertiary)
            Text(verbatim: item.sessionName)
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textSecondary)
            AgeText(model: model, since: item.since)
                .font(Typography.numeric)
                .foregroundStyle(Palette.textTertiary)
        }
        .lineLimit(1)
    }

    /// The card's button. Trusting a folder is done only here, by this click.
    func open() {
        if item.action == .trustFolder {
            model.trustFolder(of: item)
        } else {
            model.openAttention(item)
        }
    }

    func dismiss() {
        model.attention.dismiss(item.id)
    }
}

/// All / Approvals / Other, each with its count.
struct AttentionFilterBar: View {
    let queue: AttentionQueue

    var body: some View {
        HStack(spacing: Metrics.xs) {
            ForEach(AttentionFilter.allCases) { filter in
                AttentionFilterButton(queue: queue, filter: filter)
            }
        }
    }
}

struct AttentionFilterButton: View {
    let queue: AttentionQueue
    let filter: AttentionFilter

    var body: some View {
        Button(action: choose) {
            HStack(spacing: Metrics.xs) {
                Text(verbatim: filter.title)
                Text(verbatim: "\(queue.count(for: filter))")
                    .font(Typography.numeric)
                    .foregroundStyle(Palette.textTertiary)
            }
        }
        .buttonStyle(PillStyle(kind: queue.filter == filter ? .outline : .quiet))
    }

    func choose() {
        queue.filter = filter
    }
}

/// The non-approval items, under the decision cards.
struct AttentionList: View {
    let model: AppModel

    var body: some View {
        ForEach(model.attention.others) { item in
            AttentionCard(model: model, item: item)
                .transition(Motion.cardTransition)
        }
    }
}

import MCProtocol
import SwiftUI

/// "Decided for you": what rules decided and what expired, newest first, with why. The
/// user's own decisions (in the app or from the phone) are not listed.
struct DecidedFeed: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xl) {
            AreaHeader(model: model, title: "Decided for you") {
                Text(verbatim: "\(model.decidedRows.count) recent decisions")
                    .foregroundStyle(Palette.textSecondary)
            }
            if model.decidedRows.isEmpty {
                EmptyStates.nothingDecided
            } else {
                ScrollView {
                    LazyVStack(spacing: Metrics.sm) {
                        ForEach(model.decidedRows) { row in
                            DecidedRow(model: model, row: row)
                        }
                    }
                }
                .scrollIndicators(.never)
            }
        }
        .padding(Metrics.contentInset)
    }
}

struct DecidedRow: View {
    let model: AppModel
    let row: DecidedRowModel

    var body: some View {
        let outcome = Self.outcome(row.status)
        HStack(alignment: .top, spacing: Metrics.md) {
            Image(systemName: outcome.symbol)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(outcome.tone.foreground)
                .frame(width: 26, height: 26)
                .background(outcome.tone.background, in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: row.headline)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: row.summary)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
            }
            .lineLimit(1)
            Spacer(minLength: Metrics.md)
            VStack(alignment: .trailing, spacing: 3) {
                HStack(spacing: Metrics.xs) {
                    Text(verbatim: outcome.label)
                        .foregroundStyle(outcome.tone.foreground)
                    Text(verbatim: "· " + row.decidedBy)
                        .foregroundStyle(Palette.textSecondary)
                }
                .font(Typography.small.weight(.semibold))
                AgeText(model: model, since: row.decidedAt)
                    .font(Typography.numeric)
                    .foregroundStyle(Palette.textTertiary)
            }
        }
        .padding(Metrics.md + 2)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
                .strokeBorder(Palette.stroke, lineWidth: 1)
        )
    }

    static func outcome(_ status: DecisionStatus) -> (label: String, symbol: String, tone: ChipTone) {
        switch status {
        case .allowed: ("allowed", "checkmark", .success)
        case .denied: ("denied", "xmark", .danger)
        case .expired: ("expired", "clock", .neutral)
        case .pending: ("pending", "hourglass", .neutral)
        }
    }
}

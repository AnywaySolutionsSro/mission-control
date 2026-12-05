import SwiftUI

/// The Dashboard's Housekeeping card: what AI work left on the Studio's disk, what of it
/// the host calls safe to remove and why, a clean-up that happens only after the user
/// confirms the exact list, and the recent cleanups of the host's log.
struct HousekeepingCard: View {
    let model: AppModel

    var body: some View {
        let store = model.housekeeping
        DashboardCard(title: "Housekeeping", note: Self.note(store, now: model.now)) {
            if let card = store.card {
                Text(verbatim: card.headline)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                if card.rows.isEmpty {
                    Text("No AI leftovers found: no spare worktrees, build folders or old scratchpads.")
                        .font(Typography.secondary)
                        .foregroundStyle(Palette.textSecondary)
                }
                HousekeepingRows(rows: card.rows)
                if !card.totals.isEmpty {
                    Text(verbatim: "Reported only: " + card.totals.joined(separator: " · "))
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                }
                if let last = card.lastCleanup {
                    Label {
                        Text(verbatim: last)
                    } icon: {
                        Image(systemName: "checkmark.circle")
                    }
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
                }
                if store.isConfirming {
                    CleanupConfirmation(rows: card.safeRows, onConfirm: model.confirmCleanup, onCancel: model.cancelCleanup)
                } else {
                    HStack(spacing: Metrics.sm) {
                        scanButton
                        Button(action: cleanUp) {
                            PillLabel(title: "Clean up safe items…", symbol: "trash", key: nil)
                        }
                        .buttonStyle(PillStyle(kind: .outline))
                        .disabled(!model.canKeepHouse || card.safeRows.isEmpty)
                        .help("Shows exactly what would be removed, then asks")
                    }
                }
                if !card.recent.isEmpty {
                    RecentCleanupsView(model: model, recent: card.recent, now: model.now)
                }
            } else {
                Text("Looks for what AI work left behind on the Studio: spare git worktrees, build folders and old scratchpads. The scan runs on the Studio and costs nothing.")
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                scanButton
            }
        }
    }

    private var scanButton: some View {
        Button(action: scan) {
            PillLabel(title: "Scan now", symbol: "arrow.clockwise", key: nil)
        }
        .buttonStyle(PillStyle(kind: .outline))
        .disabled(!model.canKeepHouse)
    }

    static func note(_ store: HousekeepingStore, now: Date) -> String? {
        if store.isWorking { return "working…" }
        return store.card.map { "scanned " + Age.format(from: $0.scannedAt, to: now) + " ago" }
    }

    func scan() {
        model.scanLeftovers()
    }

    func cleanUp() {
        model.beginCleanup()
    }
}

/// Leftovers, one per line: whether it may go, what it is, where, how big, and why.
struct HousekeepingRows: View {
    let rows: [HousekeepingRowModel]

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            ForEach(rows) { row in
                HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
                    Image(systemName: row.isSafe ? "checkmark.circle.fill" : "minus.circle")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(row.isSafe ? Palette.success : Palette.textTertiary)
                    VStack(alignment: .leading, spacing: Metrics.xxs) {
                        Text(verbatim: row.path)
                            .font(Typography.monoSmall)
                            .foregroundStyle(Palette.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.head)
                        Text(verbatim: row.kind + " · " + row.note)
                            .font(Typography.small)
                            .foregroundStyle(Palette.textTertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: Metrics.sm)
                    Text(verbatim: row.size)
                        .font(Typography.numeric)
                        .foregroundStyle(Palette.textSecondary)
                }
            }
        }
    }
}

/// The confirmation of a clean-up: the exact items and sizes, Remove and Cancel.
struct CleanupConfirmation: View {
    let rows: [HousekeepingRowModel]
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            Text(verbatim: "Remove " + HousekeepingRowModel.summary(rows) + "?")
                .font(Typography.bodyEmphasis)
                .foregroundStyle(Palette.textPrimary)
            Text("Worktrees are removed through git, which refuses one with unsaved work; folders go to the Trash. The Studio checks every item again first.")
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            HousekeepingRows(rows: rows)
            HStack(spacing: Metrics.sm) {
                Button(action: onConfirm) {
                    PillLabel(title: "Remove " + HousekeepingRowModel.summary(rows), symbol: "trash", key: nil)
                }
                .buttonStyle(PillStyle(kind: .deny))
                Button(action: onCancel) {
                    Text("Cancel")
                }
                .buttonStyle(PillStyle(kind: .quiet))
            }
        }
        .padding(Metrics.md)
        .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
    }
}

/// A clean-up the supervisor proposed, in a thread: the same list, and the user's button.
struct CleanupProposalCard: View {
    let model: AppModel
    let messageId: UUID
    let proposal: CleanupProposalModel

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm + 2) {
            Chip(text: "Proposed clean-up", tone: .accent, symbol: "trash")
            HousekeepingRows(rows: proposal.rows)
            if model.housekeeping.confirmed.contains(messageId) {
                Chip(text: "Confirmed: the result shows on the Dashboard", tone: .success, symbol: "checkmark")
            } else {
                Button(action: confirm) {
                    PillLabel(title: "Remove " + HousekeepingRowModel.summary(proposal.rows), symbol: "trash", key: nil)
                }
                .buttonStyle(PillStyle(kind: .deny))
                .disabled(!model.canKeepHouse)
                .help("The Studio checks every item again, then removes what is still safe")
            }
        }
        .padding(Metrics.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous), stroke: Palette.accent.opacity(0.35))
    }

    func confirm() {
        model.confirmProposedCleanup(messageId: messageId, proposal: proposal)
    }
}

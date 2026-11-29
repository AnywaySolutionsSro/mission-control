import SwiftUI

/// "Recent cleanups" on the Housekeeping card: what is worth a look, then the newest
/// removals of the host's log, each with where it went and whether it can come back.
/// Read-only: a removal in the Trash is put back from Finder.
struct RecentCleanupsView: View {
    let recent: RecentCleanupsModel
    let now: Date
    /// Settings: every row received, under a card that already says "Recent cleanups".
    var showsAll = false

    var body: some View {
        let rows = showsAll ? recent.allRows : Array(recent.rows)
        VStack(alignment: .leading, spacing: Metrics.sm) {
            if !showsAll {
                Text("Recent cleanups")
                    .font(Typography.small.weight(.semibold))
                    .foregroundStyle(Palette.textSecondary)
            }
            if let worth = recent.worthALook {
                WorthALookRow(worth: worth, now: now)
            }
            ForEach(rows) { row in
                CleanupRow(row: row, now: now)
            }
            if let more = recent.more(shown: rows.count) {
                Text(verbatim: more)
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
            }
        }
    }
}

/// One removal: the path, what it was and who removed it, when, and where it went.
struct CleanupRow: View {
    let row: CleanupRowModel
    let now: Date

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
            Image(systemName: Self.symbol(row))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Palette.textTertiary)
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                Text(verbatim: row.title)
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.head)
                Text(verbatim: ([row.detail, Age.format(from: row.at, to: now) + " ago"] + [row.hint].compactMap { $0 }).joined(separator: " · "))
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: Metrics.sm)
            VStack(alignment: .trailing, spacing: Metrics.xxs) {
                Text(verbatim: row.size)
                    .font(Typography.numeric)
                    .foregroundStyle(Palette.textSecondary)
                Text(verbatim: row.outcomeLabel)
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                    .lineLimit(1)
            }
        }
    }

    static func symbol(_ row: CleanupRowModel) -> String {
        row.canRestore ? "trash" : "checkmark.circle"
    }
}

/// What the latest scan found safe but left for the user: one entry, with its size.
struct WorthALookRow: View {
    let worth: WorthALookModel
    let now: Date

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
            Image(systemName: "eye")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Palette.accent)
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                Text(verbatim: worth.title)
                    .font(Typography.small.weight(.semibold))
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: worth.detail + " Found by the scan " + Age.format(from: worth.day, to: now) + " ago.")
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Metrics.sm)
            Text(verbatim: worth.size)
                .font(Typography.numeric)
                .foregroundStyle(Palette.textSecondary)
        }
    }
}

/// Settings › Projects › Recent cleanups: the same list as the Dashboard's card, from the
/// Studio's latest report.
struct RecentCleanupsSettingsCard: View {
    let model: AppModel

    var body: some View {
        SettingsCard(title: "Recent cleanups") {
            if let recent = model.housekeeping.card?.recent, !recent.isEmpty {
                RecentCleanupsView(recent: recent, now: model.now, showsAll: true)
            } else {
                SettingsNote(symbol: "clock", text: Self.emptyNote(model.housekeeping.card?.recent))
            }
        }
    }

    /// Before the first scan, says when the list shows; after it, `RecentCleanupsModel.emptyNote`.
    static func emptyNote(_ recent: RecentCleanupsModel?) -> String {
        recent?.emptyNote ?? "Shows after the Studio’s next scan. Press Scan now on the Dashboard to see it sooner."
    }
}

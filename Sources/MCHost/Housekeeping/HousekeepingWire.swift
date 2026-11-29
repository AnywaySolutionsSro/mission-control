import Foundation
import MCProtocol

/// What housekeeping sends to clients, kept to a size that always fits one wire line
/// (`LineCodec.maxLineBytes`, 1 MiB), whatever the folders on disk are called. A name may
/// be long and made of characters that JSON writes as six bytes each.
enum HousekeepingWire {
    /// The longest path an item is sent with, in bytes. A longer one is cut and marked "…".
    static let maxPathBytes = 1_024
    /// How many paths a result lists as cleaned, and how many as left; the counts say the rest.
    static let maxListed = 100
    /// The longest cleaned path and "path: why not" line a result carries, in bytes.
    static let maxCleanedBytes = 256
    static let maxFailedBytes = 384
    /// A report is cut down until its JSON is at most this long.
    static let maxReportBytes = 512 << 10
    static let cutPathNote = "its path is too long to act on from here"

    /// The item as it is sent. One whose path is too long is sent cut (so is its id, which
    /// then names no leftover: a click cannot pick it) and not as safe; the host's own
    /// runs work on the whole path.
    static func item(_ item: HousekeepingItem) -> HousekeepingItem {
        guard item.path.utf8.count > maxPathBytes else { return item }
        return HousekeepingItem(
            kind: item.kind, path: SupervisorText.bounded(item.path, maxBytes: maxPathBytes), bytes: item.bytes, isSafe: false,
            isAutomatic: false, note: cutPathNote, cleanupClass: item.cleanupClass)
    }

    /// What a clean-up did: at most `maxListed` cleaned paths and as many reasons, each cut
    /// to its limit, with the whole counts and sizes.
    static func result(
        at: Date, automatic: Bool, cleaned: [(path: String, bytes: Int64, trashed: Bool)], failed: [(path: String, problem: String)]
    ) -> HousekeepingResult {
        HousekeepingResult(
            at: at, automatic: automatic, freedBytes: cleaned.reduce(0) { $0 + $1.bytes },
            cleaned: cleaned.prefix(maxListed).map { SupervisorText.bounded($0.path, maxBytes: maxCleanedBytes) },
            failed: failed.prefix(maxListed).map { SupervisorText.bounded($0.path, maxBytes: maxCleanedBytes) + ": " + $0.problem }
                .map { SupervisorText.bounded($0, maxBytes: maxFailedBytes) },
            trashedBytes: cleaned.reduce(0) { $0 + ($1.trashed ? $1.bytes : 0) }, cleanedCount: cleaned.count, failedCount: failed.count)
    }

    /// The report cut down until its JSON fits `maxBytes`: first the log's records, then the
    /// items, halved each time. A report that lost anything says it is not complete.
    static func fitted(_ report: HousekeepingReport, maxBytes: Int = maxReportBytes) -> HousekeepingReport {
        var fitted = report
        while size(of: fitted) > maxBytes, !(fitted.recentCleanups.isEmpty && fitted.items.isEmpty) {
            let records = fitted.recentCleanups
            let items = records.isEmpty ? Array(fitted.items.prefix(fitted.items.count / 2)) : fitted.items
            fitted = HousekeepingReport(
                scannedAt: report.scannedAt, volumeTotalBytes: report.volumeTotalBytes, volumeFreeBytes: report.volumeFreeBytes,
                items: items, totals: report.totals, isComplete: false, lastCleanup: report.lastCleanup,
                recentCleanups: Array(records.prefix(records.count / 2)), needsReviewBytes: report.needsReviewBytes)
        }
        return fitted
    }

    /// The report's length as JSON, which is what a wire line holds; over any limit when it cannot be written.
    static func size(of report: HousekeepingReport) -> Int {
        (try? JSONEncoder().encode(report))?.count ?? .max
    }
}

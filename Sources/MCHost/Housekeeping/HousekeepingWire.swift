import CryptoKit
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
    static let cutAutomaticNote = "its path is too long to pick here; an automatic run may still remove it"
    /// What a cut path starts with. A real path is absolute, so it never starts like this.
    static let cutMark = "…"

    /// The item as it is sent. One whose path is too long is sent with `cutPath` (so its id
    /// names no leftover and a click cannot pick it), as not safe, with a note that says
    /// whether an automatic run may still remove it; the host's own runs work on the whole path.
    static func item(_ item: HousekeepingItem) -> HousekeepingItem {
        guard item.path.utf8.count > maxPathBytes else { return item }
        return HousekeepingItem(
            kind: item.kind, path: cutPath(item.path), bytes: item.bytes, isSafe: false, isAutomatic: item.isAutomatic,
            note: item.isAutomatic ? cutAutomaticNote : cutPathNote, cleanupClass: item.cleanupClass)
    }

    /// A path too long to send, cut to `maxPathBytes`: `…<hash of the whole path> <its start>…`.
    /// It can equal no real path (it does not start with "/"), and two long paths that
    /// start alike still differ by their hash.
    static func cutPath(_ path: String) -> String {
        let head = cutMark + pathHash(path) + " "
        return head + SupervisorText.bounded(path, maxBytes: maxPathBytes - head.utf8.count)
    }

    /// `path` cut to at most `maxBytes` bytes keeping its last component, so a cut path still
    /// says what it was: `<start>…/<leaf>` (the leaf itself cut to half the budget). A path
    /// that fits is returned whole.
    static func cutKeepingLeaf(_ path: String, maxBytes: Int) -> String {
        guard path.utf8.count > maxBytes else { return path }
        let leaf = "/" + SupervisorText.bounded((path as NSString).lastPathComponent, maxBytes: maxBytes / 2)
        return SupervisorText.bounded(path, maxBytes: maxBytes - leaf.utf8.count) + leaf
    }

    /// The first 12 hex digits of the SHA-256 of a path: enough to tell two paths apart.
    static func pathHash(_ path: String) -> String {
        String(SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12))
    }

    /// What a clean-up did: at most `maxListed` cleaned paths and as many reasons, each cut
    /// to its limit, with the whole counts and sizes, what started it, and how many of each
    /// class `classes` (the class of every removed item, in any order) names.
    static func result(
        at: Date, mode: HousekeepingResult.Mode, cleaned: [(path: String, bytes: Int64, trashed: Bool)],
        failed: [(path: String, problem: String)], classes: [String] = []
    ) -> HousekeepingResult {
        HousekeepingResult(
            at: at, automatic: mode != .click, freedBytes: cleaned.reduce(0) { $0 + $1.bytes },
            cleaned: cleaned.prefix(maxListed).map { SupervisorText.bounded($0.path, maxBytes: maxCleanedBytes) },
            failed: failed.prefix(maxListed).map { SupervisorText.bounded($0.path, maxBytes: maxCleanedBytes) + ": " + $0.problem }
                .map { SupervisorText.bounded($0, maxBytes: maxFailedBytes) },
            trashedBytes: cleaned.reduce(0) { $0 + ($1.trashed ? $1.bytes : 0) }, cleanedCount: cleaned.count, failedCount: failed.count,
            mode: mode, classCounts: classes.reduce(into: [:]) { $0[$1, default: 0] += 1 })
    }

    /// The report cut down until its wire line fits `maxBytes`: first the log's records, then
    /// the items, halved each time. A report that lost anything says it is not complete.
    static func fitted(_ report: HousekeepingReport, maxBytes: Int = maxReportBytes) -> HousekeepingReport {
        var fitted = report
        while size(of: fitted) > maxBytes, !(fitted.recentCleanups.isEmpty && fitted.items.isEmpty) {
            let records = fitted.recentCleanups
            let items = records.isEmpty ? Array(fitted.items.prefix(fitted.items.count / 2)) : fitted.items
            fitted = HousekeepingReport(
                scannedAt: report.scannedAt, volumeTotalBytes: report.volumeTotalBytes, volumeFreeBytes: report.volumeFreeBytes,
                items: items, totals: report.totals, isComplete: false, lastCleanup: report.lastCleanup,
                recentCleanups: Array(records.prefix(records.count / 2)), needsReviewBytes: report.needsReviewBytes,
                cleanupCount: report.cleanupCount)
        }
        return fitted
    }

    /// The length of the line that carries the report, encoded as the wire encodes it
    /// (`LineCodec`, the message's envelope included); over any limit when it cannot be encoded.
    static func size(of report: HousekeepingReport) -> Int {
        (try? LineCodec.encode(ServerMessage.housekeeping(report)))?.count ?? .max
    }
}

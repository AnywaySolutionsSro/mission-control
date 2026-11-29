import Foundation
import MCProtocol
import Observation

/// One leftover, sanitized once for display. `id` is the host's, sent back as it came.
public struct HousekeepingRowModel: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: String
    public let path: String
    public let size: String
    public let note: String
    public let isSafe: Bool
    let bytes: Int64

    init(_ item: HousekeepingItem) {
        id = item.id
        kind = Self.label(item.kind)
        path = CardText.plain(item.path, maxLength: AppModel.Limits.path)
        size = HousekeepingFormat.bytes(item.bytes)
        note = CardText.plain(item.note, maxLength: AppModel.Limits.summary)
        isSafe = item.isSafe && item.kind != .unknown
        bytes = item.bytes
    }

    static func label(_ kind: HousekeepingItem.Kind) -> String {
        switch kind {
        case .worktree: "Worktree"
        case .buildFolder: "Build folder"
        case .scratchpad: "Scratchpad"
        case .unknown: "Other"
        }
    }

    /// "3 items (1.2 GB)".
    static func summary(_ rows: [HousekeepingRowModel]) -> String {
        let count = rows.count == 1 ? "1 item" : "\(rows.count) items"
        return count + " (" + HousekeepingFormat.bytes(rows.reduce(0) { $0 + $1.bytes }) + ")"
    }
}

/// The Dashboard's Housekeeping card: the host's latest scan, ready to draw.
public struct HousekeepingCardModel: Equatable, Sendable {
    /// Rows drawn; the scan may hold more.
    static let shownRows = 12

    public let rows: [HousekeepingRowModel]
    /// Every safe leftover of the scan: what "Clean up" confirms.
    public let safeRows: [HousekeepingRowModel]
    public let headline: String
    public let totals: [String]
    public let scannedAt: Date
    public let lastCleanup: String?
    /// The newest records of the host's log (at most `RecentCleanupsModel.maxRecords`): what
    /// the summary of a run counts its classes from.
    let records: [CleanupRecord]
    /// "Recent cleanups", ready to draw.
    public let recent: RecentCleanupsModel

    init(_ report: HousekeepingReport) {
        let all = report.items.map(HousekeepingRowModel.init)
        rows = Array(all.prefix(Self.shownRows))
        safeRows = all.filter(\.isSafe)
        var parts = [HousekeepingFormat.bytes(safeRows.reduce(0) { $0 + $1.bytes }) + " can be freed safely"]
        if let free = report.volumeFreeBytes, let total = report.volumeTotalBytes {
            parts.append(HousekeepingFormat.bytes(free) + " free of " + HousekeepingFormat.bytes(total))
        }
        if !report.isComplete { parts.append("sizes are lower bounds") }
        headline = parts.joined(separator: " · ")
        totals = report.totals.map { CardText.plain($0.label, maxLength: 60) + " " + HousekeepingFormat.bytes($0.bytes) }
        scannedAt = report.scannedAt
        lastCleanup = report.lastCleanup.map(Self.describe)
        records = Array(report.recentCleanups.prefix(RecentCleanupsModel.maxRecords))
        recent = RecentCleanupsModel(
            records: records, home: Self.studioHome(report.totals), needsReviewBytes: report.needsReviewBytes, scannedAt: report.scannedAt)
    }

    /// "Freed 1.2 GB (3 removed, 1 left alone)", with "automatically" when no click did it.
    /// The counts are the whole ones (the lists name the first 100 only).
    static func describe(_ result: HousekeepingResult) -> String {
        let left = result.failedCount == 0 ? "" : ", \(result.failedCount) left alone"
        return (result.automatic ? "Automatically freed " : "Freed ") + HousekeepingFormat.bytes(result.freedBytes)
            + " (\(result.cleanedCount) removed" + left + ")"
    }

    /// The Studio's home folder, as the report's Claude transcripts folder
    /// (`<home>/.claude/projects`) names it; nil when no total names one, or the one named
    /// is not an absolute path without "..". Only used to show paths under it as "~".
    static func studioHome(_ totals: [HousekeepingTotal]) -> String? {
        let suffix = "/.claude/projects"
        guard let total = totals.first(where: { $0.path.hasSuffix(suffix) }) else { return nil }
        let home = String(total.path.dropLast(suffix.count))
        guard home.hasPrefix("/"), home.count > 1, !home.split(separator: "/").contains("..") else { return nil }
        return home
    }
}

/// A clean-up the supervisor proposes: exactly these items, for the user to confirm.
public struct CleanupProposalModel: Equatable, Sendable {
    static let maxRows = 40

    public let rows: [HousekeepingRowModel]

    /// Nil for another action, or one with nothing safe to remove.
    init?(_ action: ThreadAction) {
        guard case .cleanUp(let items) = action else { return nil }
        rows = Array(items.map(HousekeepingRowModel.init).filter(\.isSafe).prefix(Self.maxRows))
        guard !rows.isEmpty else { return nil }
    }
}

/// Housekeeping on this client: the latest scan and what the user is in the middle of.
@MainActor
@Observable
public final class HousekeepingStore {
    public internal(set) var card: HousekeepingCardModel?
    /// A scan (or a clean-up, which ends in one) was asked for and has not answered.
    public internal(set) var isWorking = false
    /// The Dashboard's confirmation is open.
    public internal(set) var isConfirming = false
    /// Proposals whose clean-up the user confirmed here.
    public internal(set) var confirmed: Set<UUID> = []

    init() {}
}

/// How a cleanup class reads, one and many. A class this version does not know reads as
/// "item": shown, never guessed at.
enum CleanupClassName {
    static func of(_ cleanupClass: String) -> (one: String, many: String) {
        switch cleanupClass {
        case "appWorktree": ("worktree", "worktrees")
        case "appBuildFolder", "buildFolder": ("build folder", "build folders")
        case "scratchpad": ("scratchpad", "scratchpads")
        case "appCache": ("cache folder", "cache folders")
        case "brokerJournal": ("broker journal", "broker journals")
        case "needsReview": ("leftover", "leftovers")
        default: ("item", "items")
        }
    }
}

/// One removal of the host's log, sanitized once for display.
public struct CleanupRowModel: Identifiable, Equatable, Sendable {
    public let id: UUID
    /// The path, with the Studio's home shown as "~".
    public let title: String
    /// "Build folder · removed automatically".
    public let detail: String
    public let size: String
    /// "In the Trash", "Deleted (can be rebuilt)", "Worktree removed · its commits are in main", …
    public let outcomeLabel: String
    /// It went to the Trash, the log says where, and its path came whole: what a restore
    /// would need. (The button arrives with restoring; whether the item is still in the
    /// Trash only the Studio can tell.)
    public let canRestore: Bool
    /// What the user can do meanwhile: "Restore it from the Trash in Finder".
    public let hint: String?
    public let at: Date

    init(_ record: CleanupRecord, home: String?) {
        id = record.id
        title = CardText.plain(Self.shown(record.path, home: home), maxLength: AppModel.Limits.path)
        let name = CleanupClassName.of(record.cleanupClass).one
        detail = name.prefix(1).uppercased() + name.dropFirst() + (record.automatic ? " · removed automatically" : " · removed by you")
        size = HousekeepingFormat.bytes(record.bytes)
        outcomeLabel = Self.label(record)
        canRestore = record.outcome == .trashed && record.trashPath?.hasPrefix("/") == true && record.path.hasPrefix("/")
        hint = canRestore ? "Restore it from the Trash in Finder" : nil
        at = record.at
    }

    /// `path` with `home` (and only that folder, not one that starts alike) shown as "~".
    static func shown(_ path: String, home: String?) -> String {
        guard let home else { return path }
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    static func label(_ record: CleanupRecord) -> String {
        switch record.outcome {
        case .trashed: "In the Trash"
        case .deleted: "Deleted (can be rebuilt)"
        case .removedByGit: "Worktree removed · its commits are in " + (branch(in: record.note) ?? "another branch")
        case .restored: "Put back from the Trash"
        case .unknown: "Removed"
        }
    }

    /// The branch a worktree's note says it was merged into ("… merged into main and pushed, …").
    static func branch(in note: String) -> String? {
        guard let range = note.range(of: "merged into ") else { return nil }
        let name = note[range.upperBound...].prefix { $0 != " " && $0 != "," }
        return name.isEmpty ? nil : CardText.plain(String(name), maxLength: 60)
    }
}

/// The one "Worth a look" entry: what is safe to remove but housekeeping leaves for the
/// user, as of the latest scan. Each scan replaces it, so there is one a day at most.
public struct WorthALookModel: Equatable, Sendable {
    public let title = "Worth a look"
    public let detail = "Safe to remove, but left for you to decide: see the list above, or ask the supervisor."
    public let size: String
    public let day: Date
}

/// "Recent cleanups" on the Housekeeping card: the newest removals, and what is worth a look.
public struct RecentCleanupsModel: Equatable, Sendable {
    /// Records read from a report (the host's log keeps 200; a report carries 50).
    static let maxRecords = 200
    /// Rows drawn; `more` says how many others there are.
    static let shownRows = 8

    public let rows: [CleanupRowModel]
    public let more: Int
    public let worthALook: WorthALookModel?

    init(records: [CleanupRecord], home: String?, needsReviewBytes: Int64, scannedAt: Date) {
        rows = records.prefix(Self.shownRows).map { CleanupRowModel($0, home: home) }
        more = max(records.count - Self.shownRows, 0)
        worthALook = needsReviewBytes > 0 ? WorthALookModel(size: HousekeepingFormat.bytes(needsReviewBytes), day: scannedAt) : nil
    }

    public var isEmpty: Bool {
        rows.isEmpty && worthALook == nil
    }
}

/// The quiet summary of a clean-up: one line, as a toast and (for an automatic run) a
/// passive notification. Never a dialog.
enum HousekeepingSummary {
    /// "Freed 3.2 GB: 4 build folders, 2 scratchpads", then " (1 left alone)" and
    /// ". 1.1 GB is in the Trash until you empty it." when they apply; nil when nothing was
    /// removed. The classes come from `records`, the log's records of this run's paths (the
    /// newest of each path, made the same way, automatic or not); what they do not name is
    /// counted as other items.
    static func summary(_ result: HousekeepingResult, records: [CleanupRecord] = []) -> String? {
        guard result.cleanedCount > 0 else { return nil }
        var text = "Freed " + HousekeepingFormat.bytes(result.freedBytes) + ": " + parts(result, records: records).joined(separator: ", ")
        if result.failedCount > 0 { text += " (\(result.failedCount) left alone)" }
        if result.trashedBytes > 0 { text += ". " + HousekeepingFormat.bytes(result.trashedBytes) + " is in the Trash until you empty it." }
        return text
    }

    /// The toast's text: the summary, or what was left alone when nothing was removed.
    static func toast(_ result: HousekeepingResult, records: [CleanupRecord]) -> String {
        let text = summary(result, records: records) ?? HousekeepingCardModel.describe(result)
        return text.hasSuffix(".") ? text : text + "."
    }

    /// "4 build folders", "2 scratchpads", "1 other item": most first, then by name.
    private static func parts(_ result: HousekeepingResult, records: [CleanupRecord]) -> [String] {
        var wanted = Set(result.cleaned)
        var counts: [String: (one: String, many: String, count: Int)] = [:]
        var named = 0
        for record in records where named < result.cleanedCount && record.automatic == result.automatic {
            guard wanted.remove(record.path) != nil else { continue }
            let name = CleanupClassName.of(record.cleanupClass)
            counts[name.one, default: (name.one, name.many, 0)].count += 1
            named += 1
        }
        var parts = counts.values.sorted { ($1.count, $0.one) < ($0.count, $1.one) }.map { count($0.count, $0.one, $0.many) }
        let rest = result.cleanedCount - named
        if rest > 0 { parts.append(named == 0 ? count(rest, "item", "items") : count(rest, "other item", "other items")) }
        return parts
    }

    private static func count(_ n: Int, _ one: String, _ many: String) -> String {
        "\(n) " + (n == 1 ? one : many)
    }
}

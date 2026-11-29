import Foundation
import MCProtocol

/// How a cleanup class reads, one and many, and what its removal means. A class this
/// version does not know reads as "item": shown, never guessed at.
enum CleanupClassName {
    /// The classes whose removal goes to the Trash (a click on a `needsReview` folder too).
    static let trashClasses: Set<String> = ["buildFolder", "scratchpad", "needsReview"]
    /// The classes deleted for good that a build or the app makes again.
    static let rebuildable: Set<String> = ["appBuildFolder", "appCache"]

    static func of(_ cleanupClass: String) -> (one: String, many: String) {
        switch cleanupClass {
        case "appWorktree": ("worktree", "worktrees")
        case "appBuildFolder", "buildFolder": ("build folder", "build folders")
        case "scratchpad": ("scratchpad", "scratchpads")
        case "appCache": ("cache folder", "cache folders")
        case "brokerJournal": ("old session log", "old session logs")
        case "needsReview": ("leftover", "leftovers")
        case "helperFolder": ("helper folder", "helper folders")
        default: ("item", "items")
        }
    }
}

/// One removal of the host's log, sanitized once for display.
public struct CleanupRowModel: Identifiable, Equatable, Sendable {
    public let id: UUID
    /// The path as the host shows it (its home as "~"), or the whole path.
    public let title: String
    /// "Build folder · removed automatically".
    public let detail: String
    public let size: String
    /// "Moved to the Trash on the Studio", "Deleted (can be rebuilt)", "Deleted for good",
    /// "Worktree removed · its commits are in main", …
    public let outcomeLabel: String
    /// The host says a restore could move it back (`CleanupRecord.restorable`), it is of a
    /// class that goes to the Trash, and the log says where it is: the row offers Restore.
    /// (Whether the item is still in the Trash only the Studio can tell.)
    public let canRestore: Bool
    /// It is in the Trash by the log, of a class that goes there, and the log keeps which
    /// folder it was (`trashIdentity`): the row offers "Delete for good". The host still
    /// checks the record and the Trash first.
    public let canDelete: Bool
    /// For an item in the Trash that cannot be restored from here (its path was cut, or the
    /// log does not say which folder it was): "Restore it from the Trash in Finder".
    public let hint: String?
    public let at: Date

    init(_ record: CleanupRecord) {
        id = record.id
        title = CardText.plain(Self.shownPath(record), maxLength: AppModel.Limits.path)
        let name = CleanupClassName.of(record.cleanupClass).one
        detail = name.prefix(1).uppercased() + name.dropFirst() + (record.automatic ? " · removed automatically" : " · removed by you")
        size = HousekeepingFormat.bytes(record.bytes)
        outcomeLabel = Self.label(record)
        let inTrash = record.outcome == .trashed && CleanupClassName.trashClasses.contains(record.cleanupClass)
        canDelete = inTrash && record.trashPath?.hasPrefix("/") == true && record.trashIdentity != nil
        canRestore = canDelete && record.restorable == true && record.path.hasPrefix("/")
        hint = inTrash && !canRestore ? "Restore it from the Trash in Finder" : nil
        at = record.at
    }

    /// The host's `displayPath` when it is "~" and then the end of `path` (so it can only
    /// shorten the path, never rename it); otherwise `path`.
    static func shownPath(_ record: CleanupRecord) -> String {
        guard let shown = record.displayPath, shown.hasPrefix("~") else { return record.path }
        let rest = shown.dropFirst()
        guard rest.isEmpty || rest.hasPrefix("/"), record.path.hasSuffix(rest), record.path.count > rest.count else { return record.path }
        return shown
    }

    static func label(_ record: CleanupRecord) -> String {
        switch record.outcome {
        case .trashed: "Moved to the Trash on the Studio"
        case .deleted: CleanupClassName.rebuildable.contains(record.cleanupClass) ? "Deleted (can be rebuilt)" : "Deleted for good"
        case .removedByGit:
            "Worktree removed · its commits are in " + (record.mergedInto.map { CardText.plain($0, maxLength: 60) } ?? "another branch")
        case .restored: "Put back from the Trash"
        case .unknown: "Removed"
        }
    }
}

/// The one "Worth a look" entry: what is safe to remove but housekeeping leaves for the
/// user, as of the latest scan (`day`). Each scan replaces it, so there is one at most.
public struct WorthALookModel: Equatable, Sendable {
    public var title: String { "Worth a look" }
    public var detail: String {
        "Safe to remove, but left for you to decide: they are listed on the Housekeeping card, or ask the supervisor."
    }
    public let size: String
    public let day: Date
}

/// "Recent cleanups": the removals a report carries, and what is worth a look.
public struct RecentCleanupsModel: Equatable, Sendable {
    /// Records read from a report (the host's log keeps 200; a report carries 50).
    static let maxRecords = 200
    /// Rows the Dashboard's card draws; Settings draws them all.
    static let shownRows = 8

    /// Every row received, newest first.
    public let allRows: [CleanupRowModel]
    /// How many records the host's log holds; nil when that is not known for sure (an
    /// older host, a report cut down or incomplete, or a number that cannot be right).
    public let total: Int?
    public let worthALook: WorthALookModel?

    init(_ report: HousekeepingReport) {
        allRows = report.recentCleanups.prefix(Self.maxRecords).map(CleanupRowModel.init)
        let count = report.cleanupCount ?? -1
        total = report.isComplete && (allRows.count...Self.maxRecords).contains(count) ? count : nil
        let review = report.needsReviewBytes
        worthALook = review > 0 ? WorthALookModel(size: HousekeepingFormat.bytes(review), day: report.scannedAt) : nil
    }

    /// The rows the Dashboard's card draws.
    public var rows: ArraySlice<CleanupRowModel> {
        allRows.prefix(Self.shownRows)
    }

    public var isEmpty: Bool {
        allRows.isEmpty && worthALook == nil
    }

    /// The line under `shown` rows: "and 4 more in the last 30 days" when the log's count is
    /// known, "and at least 4 more" when only the received rows are; nil when none are left.
    public func more(shown: Int) -> String? {
        if let total {
            return total > shown ? "and \(total - shown) more in the last 30 days" : nil
        }
        return allRows.count > shown ? "and at least \(allRows.count - shown) more" : nil
    }

    /// Settings' line when there is no row: the claim that nothing was removed only when
    /// the host said its log is empty.
    public var emptyNote: String {
        total == 0 ? "Nothing was removed in the last 30 days." : "The Studio sent no recent cleanups."
    }
}

/// The quiet summary of a clean-up: one line, as a toast and (for an automatic run) a
/// passive notification. Never a dialog.
enum HousekeepingSummary {
    /// The most classes a result is read with; more is not a result this client reads.
    static let maxClasses = 64
    /// Counts over this read as "over 99,999".
    static let maxShownCount = 99_999

    /// "Freed 3.2 GB: 4 build folders, 2 scratchpads". When something went to the Trash it
    /// reads "Removed …" and says where: " (1.1 GB in the Trash on the Studio)", or after a
    /// low-disk run ". 1.1 GB is in the Trash until you empty it."; what was left alone joins
    /// the parentheses. Nil when nothing was removed. The classes are the host's own counts;
    /// without them (an older host, or counts that do not add up to what was removed) it says
    /// the total only: "Freed 1.2 GB: 3 items".
    static func summary(_ result: HousekeepingResult) -> String? {
        guard result.cleanedCount > 0 else { return nil }
        let parts = classParts(result) ?? [count(result.cleanedCount, "item", "items")]
        let trashed = result.trashedBytes > 0 ? HousekeepingFormat.bytes(result.trashedBytes) : nil
        let lowDisk = result.mode == .lowDisk
        var text = (trashed == nil ? "Freed " : "Removed ") + HousekeepingFormat.bytes(result.freedBytes) + ": " + parts.joined(separator: ", ")
        var notes: [String] = []
        if result.failedCount > 0 { notes.append(number(result.failedCount) + " left alone") }
        if let trashed, !lowDisk { notes.append(trashed + " in the Trash on the Studio") }
        if !notes.isEmpty { text += " (" + notes.joined(separator: "; ") + ")" }
        if let trashed, lowDisk { text += ". " + trashed + " is in the Trash until you empty it." }
        return text
    }

    /// The summary as a sentence (with its full stop); nil when nothing was removed.
    static func sentence(_ result: HousekeepingResult) -> String? {
        summary(result).map { $0.hasSuffix(".") ? $0 : $0 + "." }
    }

    /// The toast's text: the sentence, or what was left alone when nothing was removed.
    static func toast(_ result: HousekeepingResult) -> String {
        sentence(result) ?? HousekeepingCardModel.describe(result) + "."
    }

    /// A count as shown: "over 99,999" past `maxShownCount`.
    static func number(_ n: Int) -> String {
        n > maxShownCount ? "over 99,999" : String(n)
    }

    /// "4 build folders", "2 scratchpads": most first, then by name. Nil unless the host's
    /// counts are there, each positive, and add up exactly to `cleanedCount`.
    private static func classParts(_ result: HousekeepingResult) -> [String]? {
        guard let counts = result.classCounts, !counts.isEmpty, counts.count <= maxClasses,
              counts.values.allSatisfy({ (1...result.cleanedCount).contains($0) })
        else { return nil }
        var total = 0
        var named: [String: (one: String, many: String, count: Int)] = [:]
        for (cleanupClass, n) in counts {
            let (sum, overflow) = total.addingReportingOverflow(n)
            guard !overflow else { return nil }
            total = sum
            let name = CleanupClassName.of(cleanupClass)
            named[name.one, default: (name.one, name.many, 0)].count += n
        }
        guard total == result.cleanedCount else { return nil }
        return named.values.sorted { ($1.count, $0.one) < ($0.count, $1.one) }.map { count($0.count, $0.one, $0.many) }
    }

    private static func count(_ n: Int, _ one: String, _ many: String) -> String {
        number(n) + " " + (n == 1 ? one : many)
    }
}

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
        case .helperFolder: "Helper folder"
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
        recent = RecentCleanupsModel(report)
    }

    /// "Freed 1.2 GB (3 removed, 1 left alone)", with "automatically" when no click did it.
    /// The counts are the whole ones (the lists name the first 100 only).
    static func describe(_ result: HousekeepingResult) -> String {
        let left = result.failedCount == 0 ? "" : ", " + HousekeepingSummary.number(result.failedCount) + " left alone"
        return (result.automatic ? "Automatically freed " : "Freed ") + HousekeepingFormat.bytes(result.freedBytes)
            + " (" + HousekeepingSummary.number(result.cleanedCount) + " removed" + left + ")"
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
    /// Recent cleanups whose restore or deletion was asked for: each is asked once, until the
    /// next report.
    public internal(set) var changing: Set<UUID> = []
    /// The recent cleanup whose "Delete for good?" is open.
    public internal(set) var confirmingPurge: UUID?
    /// The size of the Studio's disk, as the last scan measured it (Settings caps the
    /// low-disk threshold at it).
    public internal(set) var volumeTotalBytes: Int64?

    init() {}
}

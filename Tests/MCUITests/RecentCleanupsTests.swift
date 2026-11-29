import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

@MainActor
enum CleanupFixtures {
    static let home = "/Users/someone"

    static func record(
        _ n: Int, _ path: String, _ cleanupClass: String, _ outcome: CleanupRecord.Outcome, bytes: Int64 = 1_000_000_000,
        trashPath: String? = nil, note: String = "", automatic: Bool = true, ago: TimeInterval = 3_600
    ) -> CleanupRecord {
        CleanupRecord(
            id: Fixtures.id(600 + n), at: Fixtures.ago(ago), path: path, bytes: bytes, cleanupClass: cleanupClass, outcome: outcome,
            trashPath: trashPath, note: note, automatic: automatic)
    }

    static let trashed = record(
        1, home + "/code/atelier/node_modules", "buildFolder", .trashed, bytes: 820_000_000,
        trashPath: home + "/.Trash/node_modules", note: "ignored by git (it can be built again), no session works here")
    static let deleted = record(
        2, home + "/Library/Application Support/Octopod/worktrees/a1/.build", "appBuildFolder", .deleted, bytes: 2_400_000_000,
        note: "ignored by git (it can be built again), no session works here")
    static let byGit = record(
        3, home + "/Library/Application Support/Octopod/worktrees/a1", "appWorktree", .removedByGit, bytes: 3_000_000,
        note: "files git ignores in it are deleted with it; clean, merged into main and pushed, its session ended")

    static func report(records: [CleanupRecord], needsReview: Int64 = 0, home: String? = home) -> HousekeepingReport {
        HousekeepingReport(
            scannedAt: Fixtures.ago(300), volumeTotalBytes: nil, volumeFreeBytes: nil, items: [],
            totals: home.map { [HousekeepingTotal(label: "Claude transcripts", path: $0 + "/.claude/projects", bytes: 1)] } ?? [],
            isComplete: true, lastCleanup: nil, recentCleanups: records, needsReviewBytes: needsReview)
    }

    /// A run's result with its log records: `classes` says how many of each class it removed.
    static func result(
        freed: Int64, classes: KeyValuePairs<String, Int>, trashed: Int64 = 0, failed: [String] = [], extra: Int = 0
    ) -> (HousekeepingResult, [CleanupRecord]) {
        var records: [CleanupRecord] = []
        for (cleanupClass, count) in classes {
            for _ in 0..<count {
                records.append(record(records.count, "/x/\(cleanupClass)/\(records.count)", cleanupClass, .trashed))
            }
        }
        let result = HousekeepingResult(
            at: Fixtures.now, automatic: true, freedBytes: freed, cleaned: records.map(\.path), failed: failed, trashedBytes: trashed,
            cleanedCount: records.count + extra)
        return (result, records)
    }
}

@MainActor
struct RecentCleanupsTests {
    typealias C = CleanupFixtures

    func summary(_ pair: (HousekeepingResult, [CleanupRecord])) -> String? {
        HousekeepingSummary.summary(pair.0, records: pair.1)
    }

    // MARK: The summary

    @Test func theSummaryIsOneQuietLine() {
        #expect(summary(C.result(freed: 3_200_000_000, classes: ["buildFolder": 4, "scratchpad": 2])) == "Freed 3.2 GB: 4 build folders, 2 scratchpads")
        // Classes that read the same are counted together; a tie goes alphabetically; one is singular.
        #expect(summary(C.result(freed: 1, classes: ["appWorktree": 1, "appBuildFolder": 1, "buildFolder": 1, "appCache": 1]))
            == "Freed 0 KB: 2 build folders, 1 cache folder, 1 worktree")
        #expect(summary(C.result(freed: 1, classes: ["brokerJournal": 2, "scratchpad": 1, "newerClass": 1]))
            == "Freed 0 KB: 2 broker journals, 1 item, 1 scratchpad")
        // What the records do not name is counted as other items; with no record at all, as items.
        #expect(summary(C.result(freed: 1, classes: ["scratchpad": 2], extra: 3)) == "Freed 0 KB: 2 scratchpads, 3 other items")
        #expect(summary(C.result(freed: 1, classes: ["scratchpad": 1], extra: 1)) == "Freed 0 KB: 1 scratchpad, 1 other item")
        let (bare, _) = C.result(freed: 5_600_000_000, classes: ["scratchpad": 1])
        #expect(HousekeepingSummary.summary(bare) == "Freed 5.6 GB: 1 item")
        // What was left alone is said, from the whole count.
        let left = HousekeepingResult(at: Fixtures.now, automatic: false, freedBytes: 1, cleaned: ["/a"], failed: ["/b: busy"], failedCount: 7)
        #expect(HousekeepingSummary.summary(left) == "Freed 0 KB: 1 item (7 left alone)")
    }

    @Test func theSummaryCountsOnlyRecordsOfThisRun() {
        let (result, records) = C.result(freed: 1, classes: ["scratchpad": 2])
        // A record of a click (not this automatic run), one of another path, and the same path
        // logged twice (an older removal of it) are not counted again.
        let click = C.record(40, result.cleaned[0], "buildFolder", .trashed, automatic: false)
        let other = C.record(41, "/elsewhere", "buildFolder", .trashed)
        let older = C.record(42, result.cleaned[1], "appCache", .deleted, ago: 90_000)
        #expect(HousekeepingSummary.summary(result, records: [click, other] + records + [older]) == "Freed 0 KB: 2 scratchpads")
        // Never more counted than the run removed, whatever the host says.
        let lying = HousekeepingResult(at: Fixtures.now, automatic: true, freedBytes: 1, cleaned: ["/a", "/a"], failed: [], cleanedCount: 1)
        #expect(lying.cleanedCount == 2)
        #expect(HousekeepingSummary.summary(lying, records: [C.record(43, "/a", "scratchpad", .trashed)]) == "Freed 0 KB: 1 scratchpad, 1 other item")
    }

    @Test func nothingRemovedMeansNoSummary() {
        let empty = HousekeepingResult(at: Fixtures.now, automatic: true, freedBytes: 0, cleaned: [], failed: [])
        #expect(HousekeepingSummary.summary(empty) == nil)
        let refused = HousekeepingResult(at: Fixtures.now, automatic: false, freedBytes: 0, cleaned: [], failed: ["/a: busy"])
        #expect(HousekeepingSummary.summary(refused) == nil)
        #expect(HousekeepingSummary.toast(refused, records: []) == "Freed 0 KB (0 removed, 1 left alone).")
    }

    @Test func aLowDiskRunSaysWhatIsStillInTheTrash() throws {
        let text = try #require(summary(C.result(freed: 3_200_000_000, classes: ["buildFolder": 4], trashed: 1_100_000_000)))
        #expect(text == "Freed 3.2 GB: 4 build folders. 1.1 GB is in the Trash until you empty it.")
        #expect(text.hasSuffix("1.1 GB is in the Trash until you empty it."))
        // The toast ends with one full stop either way.
        #expect(HousekeepingSummary.toast(C.result(freed: 1, classes: ["buildFolder": 1], trashed: 1).0, records: []) == "Freed 0 KB: 1 item. 0 KB is in the Trash until you empty it.")
        #expect(HousekeepingSummary.toast(C.result(freed: 1, classes: ["buildFolder": 1]).0, records: []) == "Freed 0 KB: 1 item.")
    }

    // MARK: The rows

    @Test func rowsSayHowEachItemWentAndWhetherItCanComeBack() {
        func row(_ record: CleanupRecord) -> CleanupRowModel { CleanupRowModel(record, home: C.home) }
        #expect(row(C.trashed).outcomeLabel == "In the Trash")
        #expect(row(C.deleted).outcomeLabel == "Deleted (can be rebuilt)")
        #expect(row(C.byGit).outcomeLabel == "Worktree removed · its commits are in main")
        #expect(row(C.trashed).canRestore && !row(C.deleted).canRestore && !row(C.byGit).canRestore)
        #expect(row(C.trashed).hint == "Restore it from the Trash in Finder")
        #expect(row(C.deleted).hint == nil)
        #expect(row(C.trashed).detail == "Build folder · removed automatically")
        #expect(row(C.trashed).size == "820 MB" && row(C.trashed).at == C.trashed.at && row(C.trashed).id == C.trashed.id)
        let clicked = C.record(4, "/x", "needsReview", .removedByGit, note: "clean, merged into release/2.0, no session uses it", automatic: false)
        #expect(row(clicked).detail == "Leftover · removed by you")
        #expect(row(clicked).outcomeLabel == "Worktree removed · its commits are in release/2.0")
        let noBranch = C.record(5, "/x", "appWorktree", .removedByGit, note: "merged into ")
        #expect(row(noBranch).outcomeLabel == "Worktree removed · its commits are in another branch")
        #expect(row(C.record(6, "/x", "scratchpad", .restored)).outcomeLabel == "Put back from the Trash")
        #expect(row(C.record(7, "/x", "scratchpad", .unknown, trashPath: "/t")).outcomeLabel == "Removed")
        // Only a Trash record with an absolute Trash path and a whole path could come back.
        #expect(!row(C.record(7, "/x", "scratchpad", .unknown, trashPath: "/t")).canRestore)
        #expect(!row(C.record(8, "/x", "scratchpad", .trashed)).canRestore)
        #expect(!row(C.record(9, "/x", "scratchpad", .trashed, trashPath: "relative")).canRestore)
        #expect(!row(C.record(10, "…0123456789ab /x…", "scratchpad", .trashed, trashPath: "/t")).canRestore)
        #expect(row(C.record(10, "…0123456789ab /x…", "scratchpad", .trashed, trashPath: "/t")).hint == nil)
    }

    @Test func pathsAreSanitizedAndHomeIsShownAsATilde() {
        #expect(CleanupRowModel(C.trashed, home: C.home).title == "~/code/atelier/node_modules")
        #expect(CleanupRowModel(C.record(1, C.home, "x", .trashed), home: C.home).title == "~")
        // Only the home folder itself: a sibling with the same start keeps its path.
        #expect(CleanupRowModel(C.record(1, C.home + "2/a", "x", .trashed), home: C.home).title == "/Users/someone2/a")
        #expect(CleanupRowModel(C.trashed, home: nil).title == C.trashed.path)
        let hostile = CleanupRowModel(
            C.record(1, C.home + "/a\u{202E}b\u{1B}[31m\n", "build\u{202E}Folder", .removedByGit, note: "merged into ma\u{202E}in, x"),
            home: C.home)
        for text in [hostile.title, hostile.outcomeLabel] {
            #expect(!text.contains("\u{202E}") && !text.contains("\u{1B}") && !text.contains("\n"))
        }
        #expect(hostile.title.hasPrefix("~/a"))
        let long = CleanupRowModel(C.record(1, "/" + String(repeating: "é", count: 5_000), "x", .trashed), home: C.home)
        #expect(long.title.count <= AppModel.Limits.path)
        // The Studio's home comes from the report's transcripts folder, and only a sound one.
        #expect(HousekeepingCardModel.studioHome(C.report(records: []).totals) == C.home)
        for bad in ["relative", "", "/a/../b"] {
            #expect(HousekeepingCardModel.studioHome([HousekeepingTotal(label: "x", path: bad + "/.claude/projects", bytes: 0)]) == nil)
        }
        #expect(HousekeepingCardModel.studioHome([HousekeepingTotal(label: "x", path: "/t", bytes: 0)]) == nil)
    }

    @Test func theWorthALookEntryAppearsOncePerDayWithItsSize() throws {
        let card = HousekeepingCardModel(C.report(records: [C.trashed, C.deleted], needsReview: 4_100_000_000))
        let worth = try #require(card.recent.worthALook)
        #expect(worth.size == "4.1 GB" && worth.day == Fixtures.ago(300))
        #expect(worth.title == "Worth a look")
        #expect(worth.detail == "Safe to remove, but left for you to decide: see the list above, or ask the supervisor.")
        #expect(card.recent.rows.map(\.id) == [C.trashed.id, C.deleted.id])
        // One entry, whatever the number of scans that day: each report replaces it.
        let later = HousekeepingCardModel(C.report(records: [C.trashed], needsReview: 2_000_000_000))
        #expect(later.recent.worthALook?.size == "2.0 GB")
        #expect(HousekeepingCardModel(C.report(records: [C.trashed])).recent.worthALook == nil)
        #expect(HousekeepingCardModel(C.report(records: [], needsReview: -5)).recent.worthALook == nil)
        #expect(HousekeepingCardModel(C.report(records: [])).recent.isEmpty)
        #expect(!card.recent.isEmpty && !later.recent.isEmpty)
    }

    @Test func theRecordsAreCappedAndTheRowsShownAreFewer() {
        let many = (0..<500).map { C.record($0, "/x/\($0)", "scratchpad", .trashed, trashPath: "/t/\($0)") }
        let card = HousekeepingCardModel(C.report(records: many))
        #expect(card.records.count == RecentCleanupsModel.maxRecords)
        #expect(card.recent.rows.count == RecentCleanupsModel.shownRows)
        #expect(card.recent.more == RecentCleanupsModel.maxRecords - RecentCleanupsModel.shownRows)
        #expect(HousekeepingCardModel(C.report(records: [C.trashed])).recent.more == 0)
    }

    // MARK: Toasts and notifications

    @Test func theSummaryIsAToastNeverAModal() async throws {
        let model = Models.typical()
        let (result, records) = C.result(freed: 3_200_000_000, classes: ["buildFolder": 4, "scratchpad": 2], trashed: 1_100_000_000)
        model.apply(.housekeeping(C.report(records: records)))
        model.apply(.housekeepingResult(result))
        #expect(model.toast?.kind == .info)
        #expect(model.toast?.message == "Freed 3.2 GB: 4 build folders, 2 scratchpads. 1.1 GB is in the Trash until you empty it.")

        let center = FakeNotificationCenter()
        let router = NotificationRouter(center: center, model: model, isAppActive: { false }, onOpen: {})
        await router.handle(.housekeepingResult(result))
        let request = try #require(center.added.first)
        #expect(request.content.body == model.toast?.message)
        // Passive: no sound, no actions to answer, nothing that asks for attention.
        #expect(request.content.interruptionLevel == .passive)
        #expect(request.content.sound == nil && request.content.categoryIdentifier.isEmpty)
        #expect(request.content.threadIdentifier == "housekeeping")
        // A run that removed nothing is not told.
        await router.handle(.housekeepingResult(HousekeepingResult(at: Fixtures.now, automatic: true, freedBytes: 0, cleaned: [], failed: ["/a: busy"])))
        #expect(center.added.count == 1)
    }

    // MARK: Views

    @Test func theRecentCleanupsInTheCard() {
        let model = Models.typical()
        let records = [C.trashed, C.deleted, C.byGit, C.record(4, "/x", "needsReview", .restored, automatic: false, ago: 90_000)]
        model.apply(.housekeeping(C.report(records: records, needsReview: 4_100_000_000)))
        let many = Models.typical()
        many.apply(.housekeeping(C.report(records: (0..<12).map { C.record($0, C.home + "/x/\($0)", "scratchpad", .trashed, trashPath: "/t") })))
        let view = Canvas(alignment: .top) {
            HStack(alignment: .top, spacing: 16) {
                HousekeepingCard(model: model).frame(width: 600)
                HousekeepingCard(model: many).frame(width: 600)
            }
        }
        assertAppearances(of: view, size: CGSize(width: 1260, height: 760), named: "recent-cleanups")
    }
}

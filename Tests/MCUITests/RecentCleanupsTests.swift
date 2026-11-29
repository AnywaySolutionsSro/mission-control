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

    static func report(records: [CleanupRecord], needsReview: Int64 = 0) -> HousekeepingReport {
        HousekeepingReport(
            scannedAt: Fixtures.ago(300), volumeTotalBytes: nil, volumeFreeBytes: nil, items: [], totals: [], isComplete: true,
            lastCleanup: nil, recentCleanups: records.map { $0.shown(home: home) }, needsReviewBytes: needsReview)
    }

    /// A run's result as the host sends it: `classes` says how many of each class it removed.
    static func result(
        freed: Int64, classes: [String: Int]?, cleaned: Int? = nil, trashed: Int64 = 0, failedCount: Int = 0,
        mode: HousekeepingResult.Mode? = .scheduled
    ) -> HousekeepingResult {
        let total = cleaned ?? classes?.values.reduce(0, +) ?? 0
        return HousekeepingResult(
            at: Fixtures.now, automatic: mode != .click, freedBytes: freed, cleaned: [], failed: [], trashedBytes: trashed,
            cleanedCount: total, failedCount: failedCount, mode: mode, classCounts: classes)
    }
}

@MainActor
struct RecentCleanupsTests {
    typealias C = CleanupFixtures

    func summary(_ result: HousekeepingResult) -> String? {
        HousekeepingSummary.summary(result)
    }

    // MARK: The summary

    @Test func theSummaryIsOneQuietLine() {
        #expect(summary(C.result(freed: 3_200_000_000, classes: ["buildFolder": 4, "scratchpad": 2])) == "Freed 3.2 GB: 4 build folders, 2 scratchpads")
        // Classes that read the same are counted together; a tie goes alphabetically; one is singular.
        #expect(summary(C.result(freed: 1, classes: ["appWorktree": 1, "appBuildFolder": 1, "buildFolder": 1, "appCache": 1]))
            == "Freed 0 KB: 2 build folders, 1 cache folder, 1 worktree")
        #expect(summary(C.result(freed: 1, classes: ["brokerJournal": 2, "scratchpad": 1, "newerClass": 1]))
            == "Freed 0 KB: 2 broker journals, 1 item, 1 scratchpad")
        #expect(summary(C.result(freed: 1, classes: ["needsReview": 2], mode: .click)) == "Freed 0 KB: 2 leftovers")
        // What was left alone is said, from the whole count.
        #expect(summary(C.result(freed: 1, classes: ["scratchpad": 1], failedCount: 7)) == "Freed 0 KB: 1 scratchpad (7 left alone)")
    }

    @Test func anOlderHostGetsTheTotalOnly() {
        // No counts at all: the total, never a guess and never "other items".
        let old = HousekeepingResult(at: Fixtures.now, automatic: false, freedBytes: 5_600_000_000, cleaned: ["/a", "/b"], failed: [])
        #expect(old.mode == nil && old.classCounts == nil)
        #expect(summary(old) == "Freed 5.6 GB: 2 items")
        #expect(summary(C.result(freed: 1, classes: nil, cleaned: 1)) == "Freed 0 KB: 1 item")
        // Counts that are not this run's (do not add up, empty, zero, negative, over the
        // total, too many classes, or adding past Int.max) are not used either.
        let wrong: [[String: Int]] = [
            ["scratchpad": 2], [:], ["scratchpad": 0, "buildFolder": 3], ["scratchpad": -1, "buildFolder": 4],
            ["scratchpad": 4], Dictionary(uniqueKeysWithValues: (0..<65).map { ("c\($0)", 1) }),
        ]
        for counts in wrong {
            #expect(summary(C.result(freed: 1, classes: counts, cleaned: 3)) == "Freed 0 KB: 3 items")
        }
        #expect(summary(C.result(freed: 1, classes: Dictionary(uniqueKeysWithValues: (0..<64).map { ("c\($0)", 1) })))
            == "Freed 0 KB: 64 items")
        #expect(summary(C.result(freed: 1, classes: ["a": Int.max, "b": Int.max], cleaned: Int.max)) == "Freed 0 KB: \(Int.max) items")
        #expect(!(summary(C.result(freed: 1, classes: ["scratchpad": 2], cleaned: 3)) ?? "").contains("other"))
    }

    @Test func nothingRemovedMeansNoSummary() {
        let empty = HousekeepingResult(at: Fixtures.now, automatic: true, freedBytes: 0, cleaned: [], failed: [])
        #expect(HousekeepingSummary.summary(empty) == nil)
        let refused = HousekeepingResult(at: Fixtures.now, automatic: false, freedBytes: 0, cleaned: [], failed: ["/a: busy"])
        #expect(HousekeepingSummary.summary(refused) == nil)
        #expect(HousekeepingSummary.toast(refused) == "Freed 0 KB (0 removed, 1 left alone).")
    }

    @Test func aLowDiskRunSaysWhatIsStillInTheTrash() throws {
        let text = try #require(summary(C.result(freed: 3_200_000_000, classes: ["buildFolder": 4], trashed: 1_100_000_000, mode: .lowDisk)))
        #expect(text == "Freed 3.2 GB: 4 build folders. 1.1 GB is in the Trash until you empty it.")
        #expect(text.hasSuffix("1.1 GB is in the Trash until you empty it."))
        // Only a low-disk run, and only when something went to the Trash.
        #expect(summary(C.result(freed: 3_200_000_000, classes: ["buildFolder": 4], mode: .lowDisk)) == "Freed 3.2 GB: 4 build folders")
        for mode in [HousekeepingResult.Mode.scheduled, .click, .unknown] {
            #expect(summary(C.result(freed: 1, classes: ["buildFolder": 1], trashed: 1, mode: mode)) == "Freed 0 KB: 1 build folder")
        }
        #expect(summary(C.result(freed: 1, classes: nil, cleaned: 1, trashed: 1, mode: nil)) == "Freed 0 KB: 1 item")
        // The toast ends with one full stop either way.
        #expect(HousekeepingSummary.toast(C.result(freed: 1, classes: ["buildFolder": 1], trashed: 1, mode: .lowDisk))
            == "Freed 0 KB: 1 build folder. 0 KB is in the Trash until you empty it.")
        #expect(HousekeepingSummary.toast(C.result(freed: 1, classes: ["buildFolder": 1])) == "Freed 0 KB: 1 build folder.")
    }

    // MARK: The rows

    @Test func rowsSayHowEachItemWentAndWhetherItCanComeBack() {
        func row(_ record: CleanupRecord) -> CleanupRowModel { CleanupRowModel(record.shown(home: C.home)) }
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
        // The host's display path is shown; the client never works out a home itself.
        #expect(CleanupRowModel(C.trashed.shown(home: C.home)).title == "~/code/atelier/node_modules")
        #expect(CleanupRowModel(C.trashed).title == C.trashed.path)
        let hostile = CleanupRowModel(
            C.record(1, C.home + "/a\u{202E}b\u{1B}[31m\n", "build\u{202E}Folder", .removedByGit, note: "merged into ma\u{202E}in, x")
                .shown(home: C.home))
        for text in [hostile.title, hostile.outcomeLabel] {
            #expect(!text.contains("\u{202E}") && !text.contains("\u{1B}") && !text.contains("\n"))
        }
        #expect(hostile.title.hasPrefix("~/a"))
        let sent = CleanupRecord(
            at: Fixtures.now, path: "/x", bytes: 1, cleanupClass: "x", outcome: .trashed, note: "", automatic: true,
            displayPath: "~/\u{202E}" + String(repeating: "é", count: 5_000))
        let long = CleanupRowModel(sent)
        #expect(long.title.count <= AppModel.Limits.path && !long.title.contains("\u{202E}") && long.title.hasPrefix("~/"))
    }

    @Test func theWorthALookEntryAppearsOncePerDayWithItsSize() throws {
        let card = HousekeepingCardModel(C.report(records: [C.trashed, C.deleted], needsReview: 4_100_000_000))
        let worth = try #require(card.recent.worthALook)
        #expect(worth.size == "4.1 GB" && worth.day == Fixtures.ago(300))
        #expect(worth.title == "Worth a look")
        #expect(worth.detail == "Safe to remove, but left for you to decide: they are listed on the Housekeeping card, or ask the supervisor.")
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
        #expect(card.recent.rows.count + card.recent.more == RecentCleanupsModel.maxRecords)
        #expect(card.recent.rows.count == RecentCleanupsModel.shownRows)
        #expect(card.recent.more == RecentCleanupsModel.maxRecords - RecentCleanupsModel.shownRows)
        #expect(HousekeepingCardModel(C.report(records: [C.trashed])).recent.more == 0)
    }

    // MARK: Toasts and notifications

    @Test func theSummaryIsAToastNeverAModal() async throws {
        let model = Models.typical()
        let result = C.result(freed: 3_200_000_000, classes: ["buildFolder": 4, "scratchpad": 2], trashed: 1_100_000_000, mode: .lowDisk)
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
        // Nor is a click.
        await router.handle(.housekeepingResult(C.result(freed: 1, classes: ["needsReview": 1], mode: .click)))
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

    @Test func theRecentCleanupsInSettings() {
        #expect(RecentCleanupsSettingsCard.emptyNote(hasScan: true) == "Nothing was removed in the last 30 days.")
        let none = Models.typical()
        let empty = Models.typical()
        empty.apply(.housekeeping(C.report(records: [])))
        let listed = Models.typical()
        listed.apply(.housekeeping(C.report(records: [C.trashed, C.deleted, C.byGit], needsReview: 4_100_000_000)))
        let view = Canvas(alignment: .top) {
            VStack(spacing: 12) {
                RecentCleanupsSettingsCard(model: none)
                RecentCleanupsSettingsCard(model: empty)
                RecentCleanupsSettingsCard(model: listed)
            }
            .frame(width: 620)
        }
        assertAppearances(of: view, size: CGSize(width: 680, height: 560), named: "recent-cleanups-settings")
    }
}

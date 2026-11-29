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
        trashPath: String? = nil, note: String = "", automatic: Bool = true, ago: TimeInterval = 3_600, restorable: Bool? = nil,
        mergedInto: String? = nil, identified: Bool = true
    ) -> CleanupRecord {
        // A record in the Trash keeps which folder it was, unless told otherwise.
        let identity = trashPath != nil && identified ? CleanupRecord.TrashIdentity(device: 1, inode: UInt64(1_000 + n)) : nil
        return CleanupRecord(
            id: Fixtures.id(600 + n), at: Fixtures.ago(ago), path: path, bytes: bytes, cleanupClass: cleanupClass, outcome: outcome,
            trashPath: trashPath, note: note, automatic: automatic, restorable: restorable, mergedInto: mergedInto,
            trashIdentity: identity)
    }

    static let trashed = record(
        1, home + "/code/atelier/node_modules", "buildFolder", .trashed, bytes: 820_000_000,
        trashPath: home + "/.Trash/node_modules", note: "ignored by git (it can be built again), no session works here", restorable: true)
    static let deleted = record(
        2, home + "/Library/Application Support/Octopod/worktrees/a1/.build", "appBuildFolder", .deleted, bytes: 2_400_000_000,
        note: "ignored by git (it can be built again), no session works here")
    static let byGit = record(
        3, home + "/Library/Application Support/Octopod/worktrees/a1", "appWorktree", .removedByGit, bytes: 3_000_000,
        note: "files git ignores in it are deleted with it; clean, merged into main and pushed, its session ended", mergedInto: "main")
    static let journal = record(
        11, home + "/Library/Application Support/Octopod/broker/s-1", "brokerJournal", .deleted, bytes: 40_000_000,
        note: "the journal of a broker that ended")

    static func report(
        records: [CleanupRecord], needsReview: Int64 = 0, count: Int? = nil, sendsCount: Bool = true, complete: Bool = true
    ) -> HousekeepingReport {
        HousekeepingReport(
            scannedAt: Fixtures.ago(300), volumeTotalBytes: nil, volumeFreeBytes: nil, items: [], totals: [], isComplete: complete,
            lastCleanup: nil, recentCleanups: records.map { $0.shown(home: home) }, needsReviewBytes: needsReview,
            cleanupCount: sendsCount ? count ?? records.count : nil)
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
            == "Freed 0 KB: 2 old session logs, 1 item, 1 scratchpad")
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
        #expect(summary(C.result(freed: 1, classes: ["a": Int.max, "b": Int.max], cleaned: Int.max)) == "Freed 0 KB: over 99,999 items")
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
        #expect(text == "Removed 3.2 GB: 4 build folders. 1.1 GB is in the Trash until you empty it.")
        #expect(text.hasSuffix("1.1 GB is in the Trash until you empty it."))
        // Nothing in the Trash: freed, and nothing about the Trash.
        #expect(summary(C.result(freed: 3_200_000_000, classes: ["buildFolder": 4], mode: .lowDisk)) == "Freed 3.2 GB: 4 build folders")
        // The toast ends with one full stop either way.
        #expect(HousekeepingSummary.toast(C.result(freed: 1, classes: ["buildFolder": 1], trashed: 1, mode: .lowDisk))
            == "Removed 0 KB: 1 build folder. 0 KB is in the Trash until you empty it.")
        #expect(HousekeepingSummary.toast(C.result(freed: 1, classes: ["buildFolder": 1])) == "Freed 0 KB: 1 build folder.")
    }

    @Test func whatWentToTheTrashIsRemovedNotFreedOnAnyRun() {
        for mode in [HousekeepingResult.Mode.scheduled, .click, .unknown] {
            #expect(summary(C.result(freed: 3_200_000_000, classes: ["buildFolder": 4, "scratchpad": 2], trashed: 1_100_000_000, mode: mode))
                == "Removed 3.2 GB: 4 build folders, 2 scratchpads (1.1 GB in the Trash on the Studio)")
        }
        #expect(summary(C.result(freed: 1, classes: nil, cleaned: 1, trashed: 1, mode: nil)) == "Removed 0 KB: 1 item (0 KB in the Trash on the Studio)")
        #expect(summary(C.result(freed: 1, classes: ["scratchpad": 1], trashed: 1, failedCount: 2))
            == "Removed 0 KB: 1 scratchpad (2 left alone; 0 KB in the Trash on the Studio)")
        #expect(summary(C.result(freed: 1, classes: ["scratchpad": 1], trashed: 1, failedCount: 2, mode: .lowDisk))
            == "Removed 0 KB: 1 scratchpad (2 left alone). 0 KB is in the Trash until you empty it.")
    }

    @Test func hugeCountsAreCapped() {
        #expect(HousekeepingSummary.number(99_999) == "99999" && HousekeepingSummary.number(100_000) == "over 99,999")
        #expect(summary(C.result(freed: 1, classes: nil, cleaned: Int.max, failedCount: Int.max)) == "Freed 0 KB: over 99,999 items (over 99,999 left alone)")
        let old = HousekeepingResult(at: Fixtures.now, automatic: false, freedBytes: 0, cleaned: [], failed: ["/a: x"], failedCount: 1_000_000)
        #expect(HousekeepingSummary.toast(old) == "Freed 0 KB (0 removed, over 99,999 left alone).")
    }

    // MARK: The rows

    @Test func rowsSayHowEachItemWentAndWhetherItCanComeBack() {
        func row(_ record: CleanupRecord) -> CleanupRowModel { CleanupRowModel(record.shown(home: C.home)) }
        #expect(row(C.trashed).outcomeLabel == "Moved to the Trash on the Studio")
        #expect(row(C.deleted).outcomeLabel == "Deleted (can be rebuilt)")
        #expect(row(C.record(12, "/c", "appCache", .deleted)).outcomeLabel == "Deleted (can be rebuilt)")
        #expect(row(C.byGit).outcomeLabel == "Worktree removed · its commits are in main")
        #expect(row(C.trashed).canRestore && !row(C.deleted).canRestore && !row(C.byGit).canRestore)
        // A restorable row has its button; one in the Trash that cannot be restored from here says how.
        #expect(row(C.trashed).hint == nil && row(C.trashed).canDelete)
        #expect(row(C.deleted).hint == nil && !row(C.deleted).canDelete && !row(C.byGit).canDelete)
        #expect(row(C.trashed).detail == "Build folder · removed automatically")
        #expect(row(C.trashed).size == "820 MB" && row(C.trashed).at == C.trashed.at && row(C.trashed).id == C.trashed.id)
        // The branch is the host's field, never read out of the note.
        let clicked = C.record(4, "/x", "needsReview", .removedByGit, note: "clean, merged into release/2.0", automatic: false, mergedInto: "release/2.1")
        #expect(row(clicked).detail == "Leftover · removed by you")
        #expect(row(clicked).outcomeLabel == "Worktree removed · its commits are in release/2.1")
        let noBranch = C.record(5, "/x", "appWorktree", .removedByGit, note: "clean, merged into main")
        #expect(row(noBranch).outcomeLabel == "Worktree removed · its commits are in another branch")
        #expect(row(C.record(6, "/x", "scratchpad", .restored)).outcomeLabel == "Put back from the Trash")
        #expect(row(C.record(7, "/x", "scratchpad", .unknown, trashPath: "/t", restorable: true)).outcomeLabel == "Removed")
        // Only a Trash record the host calls restorable, of a Trash class, with absolute paths, could come back.
        #expect(row(C.record(7, "/x", "scratchpad", .trashed, trashPath: "/t", restorable: true)).canRestore)
        #expect(row(C.record(7, "/x", "needsReview", .trashed, trashPath: "/t", restorable: true)).canRestore)
        #expect(!row(C.record(7, "/x", "scratchpad", .unknown, trashPath: "/t", restorable: true)).canRestore)
        #expect(!row(C.record(7, "/x", "scratchpad", .trashed, trashPath: "/t")).canRestore)
        #expect(!row(C.record(7, "/x", "scratchpad", .trashed, trashPath: "/t", restorable: false)).canRestore)
        #expect(row(C.record(7, "/x", "scratchpad", .trashed, trashPath: "/t", restorable: false)).canDelete)
        #expect(row(C.record(7, "/x", "scratchpad", .trashed, trashPath: "/t")).hint == "Restore it from the Trash in Finder")
        #expect(!row(C.record(7, "/x", "brokerJournal", .trashed, trashPath: "/t", restorable: true)).canDelete)
        #expect(!row(C.record(8, "/x", "scratchpad", .trashed, restorable: true)).canDelete)
        #expect(!row(C.record(9, "/x", "scratchpad", .trashed, trashPath: "relative", restorable: true)).canDelete)
        // A record that does not say which folder it was (an older host or log): no button, the Finder hint.
        let unidentified = row(C.record(15, "/x", "scratchpad", .trashed, trashPath: "/t", restorable: true, identified: false))
        #expect(!unidentified.canDelete && !unidentified.canRestore && unidentified.hint == "Restore it from the Trash in Finder")
        #expect(!row(C.record(7, "/x", "brokerJournal", .trashed, trashPath: "/t", restorable: true)).canRestore)
        #expect(!row(C.record(7, "/x", "appCache", .trashed, trashPath: "/t", restorable: true)).canRestore)
        #expect(!row(C.record(8, "/x", "scratchpad", .trashed, restorable: true)).canRestore)
        #expect(!row(C.record(9, "/x", "scratchpad", .trashed, trashPath: "relative", restorable: true)).canRestore)
        #expect(!row(C.record(10, "…0123456789ab /x…", "scratchpad", .trashed, trashPath: "/t", restorable: true)).canRestore)
    }

    @Test func anOldSessionLogIsDeletedForGoodAndNeverRestorable() {
        let row = CleanupRowModel(C.journal.shown(home: C.home))
        #expect(row.detail == "Old session log · removed automatically")
        #expect(row.outcomeLabel == "Deleted for good")
        #expect(!row.canRestore && row.hint == nil)
        #expect(HousekeepingSummary.summary(C.result(freed: 1, classes: ["brokerJournal": 2, "appCache": 1])) == "Freed 0 KB: 2 old session logs, 1 cache folder")
        // Any permanent class this version does not know is deleted for good, not "rebuilt".
        #expect(CleanupRowModel(C.record(13, "/x", "newerCache", .deleted)).outcomeLabel == "Deleted for good")
    }

    @Test func aPathCutByTheLogIsNeverRestorable() {
        // The host's cut keeps the start and the leaf, and says the record is not restorable.
        let cut = String(repeating: "a", count: 1_000) + "…/node_modules"
        let record = C.record(14, "/" + cut, "buildFolder", .trashed, trashPath: "/t", restorable: false)
        let row = CleanupRowModel(record)
        #expect(!row.canRestore && row.canDelete && row.outcomeLabel == "Moved to the Trash on the Studio")
        #expect(row.hint == "Restore it from the Trash in Finder")
        #expect(row.title.count <= AppModel.Limits.path)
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
            at: Fixtures.now, path: C.home + "/\u{202E}" + String(repeating: "é", count: 5_000), bytes: 1, cleanupClass: "x",
            outcome: .trashed, note: "", automatic: true, displayPath: "~/\u{202E}" + String(repeating: "é", count: 5_000))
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
        // The host's count is out of range here (500 records is not a log): "at least".
        let card = HousekeepingCardModel(C.report(records: many))
        #expect(card.recent.allRows.count == RecentCleanupsModel.maxRecords && card.recent.total == nil)
        #expect(card.recent.rows.count == RecentCleanupsModel.shownRows)
        #expect(card.recent.more(shown: 8) == "and at least 192 more")
        #expect(card.recent.more(shown: 200) == nil)
        #expect(HousekeepingCardModel(C.report(records: [C.trashed])).recent.more(shown: 1) == nil)
    }

    @Test func countsAreHonest() {
        let fifty = (0..<50).map { C.record($0, "/x/\($0)", "scratchpad", .trashed) }
        // The host's whole count: exact.
        let known = RecentCleanupsModel(C.report(records: fifty, count: 180))
        #expect(known.total == 180 && known.more(shown: 8) == "and 172 more in the last 30 days")
        #expect(known.more(shown: 180) == nil)
        // An older host, a report that was cut down, or a count under what was received: at least.
        for report in [C.report(records: fifty, sendsCount: false), C.report(records: fifty, count: 180, complete: false),
                       C.report(records: fifty, count: 10), C.report(records: fifty, count: -1), C.report(records: fifty, count: Int.max)] {
            let model = RecentCleanupsModel(report)
            #expect(model.total == nil && model.more(shown: 8) == "and at least 42 more")
        }
        // "Nothing was removed" only when the host said its log is empty, in a complete report.
        #expect(RecentCleanupsModel(C.report(records: [], count: 0)).emptyNote == "Nothing was removed in the last 30 days.")
        for report in [C.report(records: [], sendsCount: false), C.report(records: [], count: 0, complete: false)] {
            #expect(RecentCleanupsModel(report).emptyNote == "The Studio sent no recent cleanups.")
        }
        #expect(RecentCleanupsSettingsCard.emptyNote(nil).hasPrefix("Shows after the Studio’s next scan."))
        #expect(RecentCleanupsSettingsCard.emptyNote(RecentCleanupsModel(C.report(records: [], count: 0))) == "Nothing was removed in the last 30 days.")
    }

    @Test func aDisplayPathOnlyShortensThePath() {
        func title(_ path: String, _ shown: String?) -> String {
            CleanupRowModel(CleanupRecord(at: Fixtures.now, path: path, bytes: 1, cleanupClass: "x", outcome: .deleted, note: "", automatic: true,
                                          displayPath: shown)).title
        }
        #expect(title("/Users/someone/a/b", "~/a/b") == "~/a/b")
        #expect(title("/Users/someone", "~") == "~")
        // Not "~" and the end of the path: the path itself.
        for shown in ["~/elsewhere", "/Users/someone/a/b", "~a/b", "~/Users/someone/a/b", "", "/a/b"] {
            #expect(title("/Users/someone/a/b", shown) == "/Users/someone/a/b")
        }
        #expect(title("/a/b", "~/a/b") == "/a/b")
    }

    // MARK: Restore and delete

    @Test func theButtonsSendTheirRequestOnce() throws {
        let sent = SentMessages()
        let model = Models.typical()
        model.onSend = { sent.record($0) }
        let cut = C.record(30, "/x", "scratchpad", .trashed, trashPath: "/t", restorable: false)
        model.apply(.housekeeping(C.report(records: [C.trashed, C.deleted, cut])))
        let rows = try #require(model.housekeeping.card?.recent.allRows)
        let actions = CleanupRowActions(model: model, row: rows[0])
        actions.restore()
        actions.restore()
        #expect(sent.all == [.restoreCleanup(id: C.trashed.id)])
        #expect(model.housekeeping.changing == [C.trashed.id])
        // Asked once: no deletion either until the Studio answers.
        actions.beginPurge()
        #expect(model.housekeeping.confirmingPurge == nil)
        // A row that is not in the Trash, or not restorable, or not received, sends nothing.
        model.restoreCleanup(C.deleted.id)
        model.beginPurge(C.deleted.id)
        model.restoreCleanup(cut.id)
        model.restoreCleanup(UUID())
        #expect(sent.all.count == 1 && model.housekeeping.confirmingPurge == nil)

        // The Studio's report: the row can be asked about again. Delete asks first, then sends once.
        model.apply(.housekeeping(C.report(records: [C.trashed, C.deleted, cut])))
        #expect(model.housekeeping.changing.isEmpty)
        let cutActions = CleanupRowActions(model: model, row: rows[2])
        cutActions.beginPurge()
        #expect(model.housekeeping.confirmingPurge == cut.id && sent.all.count == 1)
        cutActions.cancelPurge()
        #expect(model.housekeeping.confirmingPurge == nil)
        model.confirmPurge()
        #expect(sent.all.count == 1)
        cutActions.beginPurge()
        cutActions.confirmPurge()
        cutActions.confirmPurge()
        #expect(sent.all == [.restoreCleanup(id: C.trashed.id), .purgeCleanup(id: cut.id)])
        #expect(model.housekeeping.confirmingPurge == nil && model.housekeeping.changing == [cut.id])

        // Restore closes an open confirmation of its own row.
        actions.beginPurge()
        #expect(model.housekeeping.confirmingPurge == C.trashed.id)
        actions.restore()
        #expect(model.housekeeping.confirmingPurge == nil && sent.all.last == .restoreCleanup(id: C.trashed.id))

        // A confirmation whose row no longer offers deletion closes with the next report.
        model.apply(.housekeeping(C.report(records: [C.trashed])))
        actions.beginPurge()
        model.apply(.housekeeping(C.report(records: [C.record(1, C.trashed.path, "buildFolder", .restored)])))
        #expect(model.housekeeping.confirmingPurge == nil)
        // One that still does stays open.
        model.apply(.housekeeping(C.report(records: [C.trashed])))
        actions.beginPurge()
        model.apply(.housekeeping(C.report(records: [C.trashed])))
        #expect(model.housekeeping.confirmingPurge == C.trashed.id)

        // An error from the Studio gives a waiting row its buttons back.
        model.apply(.housekeeping(C.report(records: [C.trashed])))
        actions.restore()
        #expect(model.housekeeping.changing == [C.trashed.id])
        model.apply(.error("something is already at that path"))
        #expect(model.housekeeping.changing.isEmpty && model.toast?.message == "something is already at that path")

        // A dropped link: nothing is waiting, nothing is open, and nothing is sent while it is down.
        actions.restore()
        model.apply(.failed("no route"))
        #expect(model.housekeeping.changing.isEmpty && model.housekeeping.confirmingPurge == nil)
        let before = sent.all.count
        actions.restore()
        actions.beginPurge()
        model.confirmPurge()
        #expect(sent.all.count == before && model.housekeeping.confirmingPurge == nil)
    }

    @Test func aDeletionIsProvenOnALaptopAndDecliningSendsNothing() async throws {
        let sent = SentMessages()
        let model = Models.typical()
        model.onSend = { sent.record($0) }
        let signer = FakePresenceSigner()
        model.presenceSigner = signer
        model.apply(.housekeeping(C.report(records: [C.trashed])))
        // Declined (Touch ID cancelled): nothing is sent, and the row has its buttons again.
        signer.declines = true
        model.beginPurge(C.trashed.id)
        model.confirmPurge()
        #expect(await waitUntil { model.housekeeping.changing.isEmpty })
        #expect(sent.all.isEmpty && signer.signed == [.purgeCleanup(id: C.trashed.id)])
        // Signed: sent once, with the proof for this record.
        signer.declines = false
        model.beginPurge(C.trashed.id)
        model.confirmPurge()
        #expect(await waitUntil { !sent.all.isEmpty })
        guard case .purgeCleanup(let id, let proof?)? = sent.all.first else { Issue.record("no proof: \(sent.all)"); return }
        #expect(id == C.trashed.id && sent.all.count == 1)
        #expect(proof.signedAt == Date(timeIntervalSince1970: 1_800_000_000))
        // A restore asks for nothing.
        model.apply(.housekeeping(C.report(records: [C.trashed])))
        model.restoreCleanup(C.trashed.id)
        #expect(signer.signed.count == 2 && sent.all.last == .restoreCleanup(id: C.trashed.id))
    }

    @Test func theRowsInTheTrashShowTheirButtons() {
        let model = Models.typical()
        model.onSend = { _ in }
        let cut = C.record(30, C.home + "/code/a-very-long-path/that/was/cut", "scratchpad", .trashed, trashPath: "/t", restorable: false)
        let other = C.record(31, C.home + "/code/atelier/.build", "buildFolder", .trashed, trashPath: "/t2", restorable: true)
        let asked = C.record(32, C.home + "/scratch/s-4", "scratchpad", .trashed, trashPath: "/t3", restorable: true)
        let older = C.record(33, C.home + "/scratch/s-5", "scratchpad", .trashed, trashPath: "/t4", restorable: true, identified: false)
        model.apply(.housekeeping(C.report(records: [C.trashed, cut, other, asked, older, C.deleted])))
        model.beginPurge(other.id)
        model.restoreCleanup(asked.id)
        let view = Canvas(alignment: .top) {
            HousekeepingCard(model: model).frame(width: 600)
        }
        assertAppearances(of: view, size: CGSize(width: 640, height: 720), named: "recent-cleanups-actions")
    }

    // MARK: Toasts and notifications

    @Test func theSummaryIsAToastNeverAModal() async throws {
        let model = Models.typical()
        let result = C.result(freed: 3_200_000_000, classes: ["buildFolder": 4, "scratchpad": 2], trashed: 1_100_000_000, mode: .lowDisk)
        model.apply(.housekeepingResult(result))
        #expect(model.toast?.kind == .info)
        #expect(model.toast?.message == "Removed 3.2 GB: 4 build folders, 2 scratchpads. 1.1 GB is in the Trash until you empty it.")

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
        let records = [C.trashed, C.deleted, C.byGit, C.journal, C.record(4, "/x", "needsReview", .restored, automatic: false, ago: 90_000)]
        model.apply(.housekeeping(C.report(records: records, needsReview: 4_100_000_000)))
        let many = Models.typical()
        many.apply(.housekeeping(C.report(records: (0..<12).map { C.record($0, C.home + "/x/\($0)", "scratchpad", .trashed, trashPath: "/t", restorable: true) }, sendsCount: false)))
        let view = Canvas(alignment: .top) {
            HStack(alignment: .top, spacing: 16) {
                HousekeepingCard(model: model).frame(width: 600)
                HousekeepingCard(model: many).frame(width: 600)
            }
        }
        assertAppearances(of: view, size: CGSize(width: 1260, height: 760), named: "recent-cleanups")
    }

    @Test func theRecentCleanupsInSettings() {
        let none = Models.typical()
        let empty = Models.typical()
        empty.apply(.housekeeping(C.report(records: [], count: 0)))
        let listed = Models.typical()
        listed.apply(.housekeeping(C.report(records: [C.trashed, C.deleted, C.byGit, C.journal] + (0..<6).map {
            C.record(20 + $0, C.home + "/x/\($0)", "scratchpad", .trashed, trashPath: "/t", restorable: true)
        }, needsReview: 4_100_000_000, count: 30)))
        let view = Canvas(alignment: .top) {
            VStack(spacing: 12) {
                RecentCleanupsSettingsCard(model: none)
                RecentCleanupsSettingsCard(model: empty)
                RecentCleanupsSettingsCard(model: listed)
            }
            .frame(width: 620)
        }
        assertAppearances(of: view, size: CGSize(width: 680, height: 900), named: "recent-cleanups-settings")
    }
}

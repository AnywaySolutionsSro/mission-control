import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// What housekeeping sends always fits one wire line, whatever folders are called.
@Suite struct HousekeepingWireTests {
    /// A path of `bytes` bytes made of a control character, which JSON writes as six bytes each.
    static func hostile(_ bytes: Int, _ name: String = "") -> String {
        "/" + String(repeating: "\u{1}", count: bytes - 1 - name.utf8.count) + name
    }

    func wireBytes(_ message: ServerMessage) throws -> Int {
        try LineCodec.encode(message).count
    }

    @Test func anItemWithAPathTooLongIsSentCutAndCannotBePicked() {
        let short = HousekeepingItem(kind: .buildFolder, path: "/p/.build", bytes: 5, isSafe: true, isAutomatic: true, note: "n", cleanupClass: "buildFolder")
        #expect(HousekeepingWire.item(short) == short)
        let edge = HousekeepingItem(kind: .buildFolder, path: Self.hostile(HousekeepingWire.maxPathBytes), bytes: 5, isSafe: true, isAutomatic: true, note: "n")
        #expect(HousekeepingWire.item(edge) == edge)
        let long = HousekeepingItem(
            kind: .scratchpad, path: Self.hostile(5_000, "end"), bytes: 7, isSafe: true, isAutomatic: true, note: "n", cleanupClass: "scratchpad")
        let sent = HousekeepingWire.item(long)
        #expect(sent.path.utf8.count <= HousekeepingWire.maxPathBytes && sent.path.hasSuffix("…") && sent.id == "scratchpad:" + sent.path)
        #expect(sent.path.hasPrefix("…" + HousekeepingWire.pathHash(long.path) + " /"))
        #expect(sent.id != long.id && !sent.isSafe && sent.bytes == 7 && sent.kind == .scratchpad && sent.cleanupClass == "scratchpad")
        // It says truthfully whether an automatic run may still take it.
        #expect(sent.isAutomatic && sent.note == "its path is too long to pick here; an automatic run may still remove it")
        let review = HousekeepingWire.item(HousekeepingItem(
            kind: .worktree, path: long.path, bytes: 7, isSafe: true, isAutomatic: false, note: "n", cleanupClass: "needsReview"))
        #expect(!review.isAutomatic && !review.isSafe && review.note == "its path is too long to act on from here")
        // A cut path is no real path, and two long paths that start alike are still two ids.
        let twin = HousekeepingWire.item(HousekeepingItem(
            kind: .scratchpad, path: Self.hostile(5_000, "other"), bytes: 7, isSafe: true, isAutomatic: true, note: "n"))
        #expect(twin.id != sent.id && twin.path.dropFirst(14) == sent.path.dropFirst(14))
        #expect(!sent.path.hasPrefix("/") && HousekeepingWire.pathHash("/a").count == 12)
        // Even a real folder named like a cut path keeps its own id: it starts with "/".
        let real = HousekeepingItem(kind: .scratchpad, path: "/" + sent.path, bytes: 1, isSafe: true, isAutomatic: true, note: "n")
        #expect(HousekeepingWire.item(real).id != sent.id)
    }

    @Test func aResultOfThousandsOfRemovalsListsAHundredAndCountsTheRest() throws {
        let cleaned = (0..<8_000).map { (path: Self.hostile(1_000, "c\($0)"), bytes: Int64(10), trashed: $0 % 2 == 0) }
        let failed = (0..<8_000).map { (path: Self.hostile(1_000, "f\($0)"), problem: String(repeating: "\u{2}", count: 500)) }
        let result = HousekeepingWire.result(
            at: Date(timeIntervalSince1970: 5), mode: .scheduled, cleaned: cleaned, failed: failed,
            classes: Array(repeating: "buildFolder", count: 5_000) + Array(repeating: "scratchpad", count: 3_000))
        #expect(result.cleaned.count == 100 && result.failed.count == 100)
        #expect(result.cleanedCount == 8_000 && result.failedCount == 8_000)
        #expect(result.freedBytes == 80_000 && result.trashedBytes == 40_000 && result.automatic)
        #expect(result.mode == .scheduled && result.classCounts == ["buildFolder": 5_000, "scratchpad": 3_000])
        #expect(result.cleaned.allSatisfy { $0.utf8.count <= HousekeepingWire.maxCleanedBytes && $0.hasSuffix("…") })
        #expect(result.failed.allSatisfy { $0.utf8.count <= HousekeepingWire.maxFailedBytes && $0.contains("…: ") })
        #expect(try wireBytes(.housekeepingResult(result)) <= HousekeepingWire.maxReportBytes)
        // A small one is sent whole.
        let small = HousekeepingWire.result(
            at: Date(timeIntervalSince1970: 5), mode: .click, cleaned: [("/p/.build", 4, true), ("/w", 6, false)], failed: [("/q", "busy")],
            classes: ["needsReview", "needsReview"])
        #expect(small == HousekeepingResult(
            at: Date(timeIntervalSince1970: 5), automatic: false, freedBytes: 10, cleaned: ["/p/.build", "/w"], failed: ["/q: busy"], trashedBytes: 4,
            mode: .click, classCounts: ["needsReview": 2]))
        #expect(small.cleanedCount == 2 && small.failedCount == 1)
    }

    @Test func aReportIsCutDownUntilItFitsAndSaysItIsNotComplete() throws {
        let items = (0..<HousekeepingReport.maxItems).map {
            HousekeepingWire.item(HousekeepingItem(
                kind: .buildFolder, path: Self.hostile(3_000, "i\($0)"), bytes: 1, isSafe: true, isAutomatic: true,
                note: String(repeating: "\u{3}", count: 200), cleanupClass: "buildFolder"))
        }
        let records = (0..<50).map {
            CleanupLog.fitted(CleanupRecord(
                at: Date(timeIntervalSince1970: TimeInterval($0)), path: Self.hostile(3_000), bytes: 1, cleanupClass: "buildFolder", outcome: .trashed,
                trashPath: Self.hostile(1_000), note: String(repeating: "\u{4}", count: 3_000), automatic: true))
        }
        let cleaned = (0..<8_000).map { (path: Self.hostile(1_000, "c\($0)"), bytes: Int64(1), trashed: true) }
        let last = HousekeepingWire.result(at: Date(timeIntervalSince1970: 5), mode: .lowDisk, cleaned: cleaned, failed: cleaned.map { ($0.path, "x") })
        func report(items: [HousekeepingItem], records: [CleanupRecord]) -> HousekeepingReport {
            HousekeepingReport(
                scannedAt: Date(timeIntervalSince1970: 9), volumeTotalBytes: 10, volumeFreeBytes: 5, items: items,
                totals: [HousekeepingTotal(label: "Claude transcripts", path: "/t", bytes: 9)], isComplete: true, lastCleanup: last,
                recentCleanups: records, needsReviewBytes: 77, cleanupCount: 180)
        }
        let worst = report(items: items, records: records)
        #expect(try JSONEncoder().encode(worst).count > 1 << 20)
        let fitted = HousekeepingWire.fitted(worst)
        // Measured as the wire writes it, envelope and all.
        #expect(try wireBytes(.housekeeping(fitted)) <= HousekeepingWire.maxReportBytes && !fitted.isComplete)
        #expect(try HousekeepingWire.size(of: fitted) == wireBytes(.housekeeping(fitted)))
        #expect(HousekeepingWire.size(of: worst) == .max)
        // Records go first, then items; the rest of the report stays.
        #expect(fitted.recentCleanups.isEmpty && fitted.items.count < items.count && !fitted.items.isEmpty)
        #expect(fitted.items == Array(items.prefix(fitted.items.count)))
        #expect(fitted.cleanupCount == 180)
        #expect(fitted.lastCleanup == last && fitted.needsReviewBytes == 77 && fitted.totals == worst.totals && fitted.scannedAt == worst.scannedAt)
        // Dropping some records is enough when the items are few.
        let some = HousekeepingWire.fitted(report(items: Array(items.prefix(2)), records: records), maxBytes: 600_000)
        #expect(some.items.count == 2 && !some.recentCleanups.isEmpty && some.recentCleanups.count < 50 && !some.isComplete)
        #expect(some.recentCleanups == Array(records.prefix(some.recentCleanups.count)))
        // A report that fits is sent as it is.
        let small = report(items: Array(items.prefix(1)), records: Array(records.prefix(1)))
        #expect(HousekeepingWire.fitted(small) == small && small.isComplete)
        // One that can never fit loses everything that can go, and the loop ends.
        let bare = HousekeepingWire.fitted(worst, maxBytes: 10)
        #expect(bare.items.isEmpty && bare.recentCleanups.isEmpty && !bare.isComplete && bare.lastCleanup == last)
        #expect(HousekeepingWire.fitted(report(items: [], records: []), maxBytes: 10).lastCleanup == last)
    }
}

import Foundation
import Testing
@testable import MCProtocol

@Suite struct HousekeepingProtocolTests {
    static let item = HousekeepingItem(
        kind: .worktree, path: "/Users/me/code/app/wt", bytes: 4_600_000_000, isSafe: true, isAutomatic: true, note: "clean")
    static let result = HousekeepingResult(
        at: Date(timeIntervalSince1970: 10), automatic: false, freedBytes: 5, cleaned: ["/a"], failed: ["/b: busy"])

    @Test func housekeepingRoundTripsAndNewerKindsStayReadable() throws {
        let other = HousekeepingItem(kind: .buildFolder, path: "/p/.build", bytes: 7, isSafe: false, isAutomatic: false, note: "no")
        let report = HousekeepingReport(
            scannedAt: Date(timeIntervalSince1970: 20), volumeTotalBytes: 100, volumeFreeBytes: nil, items: [Self.item, other],
            totals: [HousekeepingTotal(label: "Transcripts", path: "/t", bytes: 9)], isComplete: false, lastCleanup: Self.result)
        #expect(report.reclaimableBytes == 4_600_000_000)
        #expect(Self.item.id == "worktree:/Users/me/code/app/wt")
        let answers: [ServerMessage] = [.housekeeping(report), .housekeepingResult(Self.result)]
        for answer in answers {
            #expect(try LineCodec.decode(ServerMessage.self, from: try LineCodec.encode(answer).dropLast()) == answer)
        }
        let requests: [ClientMessage] = [
            .scanLeftovers, .cleanUpLeftovers(ids: [Self.item.id]),
            .restoreCleanup(id: UUID()), .purgeCleanup(id: UUID()),
        ]
        for request in requests {
            #expect(try LineCodec.decode(ClientMessage.self, from: try LineCodec.encode(request).dropLast()) == request)
        }
        let action = ThreadAction.cleanUp(items: [Self.item])
        #expect(try JSONDecoder().decode(ThreadAction.self, from: try JSONEncoder().encode(action)) == action)
        // A kind a newer host invents is shown, and never one this client would clean.
        var object = try JSONDecoder().decode([String: JSONValue].self, from: try JSONEncoder().encode(Self.item))
        object["kind"] = .string("dockerImage")
        #expect(try JSONDecoder().decode(HousekeepingItem.self, from: try JSONEncoder().encode(object)).kind == .unknown)
    }

    @Test func cleanupsTravelWithTheReportAndOlderHostsStillRead() throws {
        let record = CleanupRecord(
            at: Date(timeIntervalSince1970: 30), path: "/p/.build", bytes: 7, cleanupClass: "buildFolder", outcome: .trashed,
            trashPath: "/Users/me/.Trash/.build", note: "ignored by git", automatic: true)
        let byGit = CleanupRecord(
            at: Date(timeIntervalSince1970: 31), path: "/w", bytes: 9, cleanupClass: "appWorktree", outcome: .removedByGit,
            note: "clean, merged into main", automatic: true)
        #expect(byGit.trashPath == nil && byGit.id != record.id)
        let result = HousekeepingResult(
            at: Date(timeIntervalSince1970: 32), automatic: true, freedBytes: 16, cleaned: ["/p/.build", "/w"], failed: [], trashedBytes: 7)
        let report = HousekeepingReport(
            scannedAt: Date(timeIntervalSince1970: 40), volumeTotalBytes: 100, volumeFreeBytes: 5, items: [Self.item], totals: [],
            isComplete: true, lastCleanup: result, recentCleanups: [byGit, record], needsReviewBytes: 4_096)
        let read = try JSONDecoder().decode(HousekeepingReport.self, from: try JSONEncoder().encode(report))
        #expect(read == report && read.recentCleanups == [byGit, record] && read.needsReviewBytes == 4_096)
        #expect(read.lastCleanup?.trashedBytes == 7)
        // A host from before the log: no cleanups, nothing to review, nothing in the Trash.
        var old = try JSONDecoder().decode([String: JSONValue].self, from: try JSONEncoder().encode(report))
        old["recentCleanups"] = nil
        old["needsReviewBytes"] = nil
        old["lastCleanup"] = try JSONDecoder().decode(JSONValue.self, from: try JSONEncoder().encode(Self.result))
        if case .object(var last)? = old["lastCleanup"] {
            last["trashedBytes"] = nil
            last["cleanedCount"] = nil
            last["failedCount"] = nil
            old["lastCleanup"] = .object(last)
        }
        let older = try JSONDecoder().decode(HousekeepingReport.self, from: try JSONEncoder().encode(old))
        #expect(older.recentCleanups.isEmpty && older.needsReviewBytes == 0)
        #expect(older.lastCleanup == Self.result && older.lastCleanup?.trashedBytes == 0)
        // Counts: as many as listed unless the host says there were more; never fewer.
        #expect(Self.result.cleanedCount == 1 && Self.result.failedCount == 1)
        let many = HousekeepingResult(
            at: Date(timeIntervalSince1970: 1), automatic: true, freedBytes: 9, cleaned: ["/a"], failed: [], cleanedCount: 8_000, failedCount: 12)
        let readMany = try JSONDecoder().decode(HousekeepingResult.self, from: try JSONEncoder().encode(many))
        #expect(readMany == many && readMany.cleanedCount == 8_000 && readMany.failedCount == 12)
        var lying = try JSONDecoder().decode([String: JSONValue].self, from: try JSONEncoder().encode(Self.result))
        lying["cleanedCount"] = .number(0)
        lying["failedCount"] = .number(-4)
        let corrected = try JSONDecoder().decode(HousekeepingResult.self, from: try JSONEncoder().encode(lying))
        #expect(corrected.cleanedCount == 1 && corrected.failedCount == 1)
        #expect(HousekeepingResult(at: Date(), automatic: false, freedBytes: 0, cleaned: ["/a"], failed: [], cleanedCount: 0).cleanedCount == 1)
        // An outcome a newer host invents is read, as unknown.
        var object = try JSONDecoder().decode([String: JSONValue].self, from: try JSONEncoder().encode(record))
        object["outcome"] = .string("archived")
        #expect(try JSONDecoder().decode(CleanupRecord.self, from: try JSONEncoder().encode(object)).outcome == .unknown)
        // A report that is not one is refused.
        #expect(throws: (any Error).self) { try JSONDecoder().decode(HousekeepingReport.self, from: Data("{}".utf8)) }
        #expect(throws: (any Error).self) { try JSONDecoder().decode(HousekeepingResult.self, from: Data("{}".utf8)) }
    }

    @Test func restoreAndPurgeNameOneRecordByItsId() throws {
        let id = UUID()
        let line = String(decoding: try LineCodec.encode(ClientMessage.restoreCleanup(id: id)), as: UTF8.self)
        #expect(line.contains("restoreCleanup") && line.contains(id.uuidString))
        let purge = String(decoding: try LineCodec.encode(ClientMessage.purgeCleanup(id: id)), as: UTF8.self)
        #expect(purge.contains("purgeCleanup") && purge.contains(id.uuidString))
        // An id that is not one is not a request.
        let bad = Data(line.replacingOccurrences(of: id.uuidString, with: "../../etc").utf8).dropLast()
        #expect(throws: (any Error).self) { try LineCodec.decode(ClientMessage.self, from: bad) }
    }

    @Test func sizesReadTheSameEverywhere() {
        #expect(HousekeepingFormat.bytes(267_000_000_000) == "267.0 GB")
        #expect(HousekeepingFormat.bytes(4_560_000_000) == "4.6 GB")
        #expect(HousekeepingFormat.bytes(320_400_000) == "320 MB")
        #expect(HousekeepingFormat.bytes(12_000) == "12 KB")
        #expect(HousekeepingFormat.bytes(0) == "0 KB" && HousekeepingFormat.bytes(-5) == "0 KB")
    }

    @Test func aResultSaysWhatStartedItAndHowManyOfEachClassAndOlderHostsStillRead() throws {
        let result = HousekeepingResult(
            at: Date(timeIntervalSince1970: 1), automatic: true, freedBytes: 9, cleaned: ["/a", "/b"], failed: [], trashedBytes: 4,
            mode: .lowDisk, classCounts: ["buildFolder": 1, "scratchpad": 1])
        let read = try JSONDecoder().decode(HousekeepingResult.self, from: try JSONEncoder().encode(result))
        #expect(read == result && read.mode == .lowDisk && read.classCounts == ["buildFolder": 1, "scratchpad": 1])
        // An older host sends neither.
        var old = try JSONDecoder().decode([String: JSONValue].self, from: try JSONEncoder().encode(result))
        old["mode"] = nil
        old["classCounts"] = nil
        let older = try JSONDecoder().decode(HousekeepingResult.self, from: try JSONEncoder().encode(old))
        #expect(older.mode == nil && older.classCounts == nil)
        // A mode a newer host invents is read as unknown.
        old["mode"] = .string("weekly")
        #expect(try JSONDecoder().decode(HousekeepingResult.self, from: try JSONEncoder().encode(old)).mode == .unknown)
        for mode in [HousekeepingResult.Mode.scheduled, .click, .unknown] {
            old["mode"] = .string(mode.rawValue)
            #expect(try JSONDecoder().decode(HousekeepingResult.self, from: try JSONEncoder().encode(old)).mode == mode)
        }
    }

    @Test func aRecordIsShownWithTheHostsHomeAsATilde() throws {
        func record(_ path: String) -> CleanupRecord {
            CleanupRecord(at: Date(timeIntervalSince1970: 1), path: path, bytes: 1, cleanupClass: "x", outcome: .trashed, note: "", automatic: true)
        }
        #expect(record("/Users/someone/code/.build").shown(home: "/Users/someone").displayPath == "~/code/.build")
        #expect(record("/Users/someone").shown(home: "/Users/someone").displayPath == "~")
        // A folder that only starts like the home keeps its path; so does one elsewhere.
        #expect(record("/Users/someone2/a").shown(home: "/Users/someone").displayPath == "/Users/someone2/a")
        #expect(record("/private/tmp/a").shown(home: "/Users/someone").displayPath == "/private/tmp/a")
        // No home, or not an absolute one: nothing is set.
        for home in ["", "/", "relative"] {
            #expect(record("/a").shown(home: home).displayPath == nil)
        }
        let original = record("/Users/someone/a")
        let shown = original.shown(home: "/Users/someone")
        // Everything else is the record's own.
        #expect(shown.id == original.id && shown.path == original.path && shown.outcome == original.outcome && shown.at == original.at)
        let read = try JSONDecoder().decode(CleanupRecord.self, from: try JSONEncoder().encode(shown))
        #expect(read == shown)
        // From an older host: absent.
        var old = try JSONDecoder().decode([String: JSONValue].self, from: try JSONEncoder().encode(shown))
        old["displayPath"] = nil
        #expect(try JSONDecoder().decode(CleanupRecord.self, from: try JSONEncoder().encode(old)).displayPath == nil)
    }

    @Test func newerFieldsThatAreMalformedReadAsAbsent() throws {
        let result = HousekeepingResult(
            at: Date(timeIntervalSince1970: 1), automatic: true, freedBytes: 9, cleaned: ["/a"], failed: [], mode: .scheduled,
            classCounts: ["scratchpad": 1])
        var object = try JSONDecoder().decode([String: JSONValue].self, from: try JSONEncoder().encode(result))
        object["mode"] = .number(3)
        object["classCounts"] = .string("many")
        let read = try JSONDecoder().decode(HousekeepingResult.self, from: try JSONEncoder().encode(object))
        #expect(read.mode == nil && read.classCounts == nil && read.cleanedCount == 1 && read.freedBytes == 9)
        // The log's count: carried, absent from older hosts, absent when malformed.
        let report = HousekeepingReport(
            scannedAt: Date(timeIntervalSince1970: 2), volumeTotalBytes: nil, volumeFreeBytes: nil, items: [], totals: [], isComplete: true,
            lastCleanup: nil, cleanupCount: 120)
        #expect(try JSONDecoder().decode(HousekeepingReport.self, from: try JSONEncoder().encode(report)).cleanupCount == 120)
        var old = try JSONDecoder().decode([String: JSONValue].self, from: try JSONEncoder().encode(report))
        old["cleanupCount"] = nil
        #expect(try JSONDecoder().decode(HousekeepingReport.self, from: try JSONEncoder().encode(old)).cleanupCount == nil)
        old["cleanupCount"] = .string("lots")
        #expect(try JSONDecoder().decode(HousekeepingReport.self, from: try JSONEncoder().encode(old)).cleanupCount == nil)
    }

    @Test func aRecordCarriesWhetherItCanComeBackAndWhereItsCommitsAre() throws {
        let record = CleanupRecord(
            at: Date(timeIntervalSince1970: 1), path: "/w", bytes: 1, cleanupClass: "appWorktree", outcome: .removedByGit, note: "n",
            automatic: true, restorable: false, mergedInto: "main")
        let read = try JSONDecoder().decode(CleanupRecord.self, from: try JSONEncoder().encode(record))
        #expect(read == record && read.restorable == false && read.mergedInto == "main")
        // Showing it keeps both; replacing them keeps what is not given.
        #expect(record.shown(home: "/Users/someone").mergedInto == "main" && record.shown(home: "/x").restorable == false)
        #expect(record.with(displayPath: "~/w", restorable: true, mergedInto: "dev").restorable == true)
        #expect(record.with(displayPath: nil).mergedInto == "main")
        var old = try JSONDecoder().decode([String: JSONValue].self, from: try JSONEncoder().encode(record))
        old["restorable"] = nil
        old["mergedInto"] = nil
        let older = try JSONDecoder().decode(CleanupRecord.self, from: try JSONEncoder().encode(old))
        #expect(older.restorable == nil && older.mergedInto == nil)
    }
}

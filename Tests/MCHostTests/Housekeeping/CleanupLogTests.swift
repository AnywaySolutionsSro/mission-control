import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCHost

@Suite struct CleanupLogTests {
    struct Fixture {
        let folder = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-log-" + UUID().uuidString.prefix(8))
        let logs = GitLog()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var file: URL { folder.appendingPathComponent("cleanup-log.json") }
        var log: CleanupLog { CleanupLog(file: file, log: logs.append) }

        init() throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        func record(_ name: String, ago: TimeInterval = 0, outcome: CleanupRecord.Outcome = .trashed, trash: String? = "/t/x") -> CleanupRecord {
            CleanupRecord(
                at: now.addingTimeInterval(-ago), path: "/p/" + name, bytes: 10, cleanupClass: "buildFolder", outcome: outcome,
                trashPath: trash, note: "ignored by git", automatic: true)
        }

        func cleanup() { try? FileManager.default.removeItem(at: folder) }
    }

    @Test func theLogKeepsTwoHundredRecordsForThirtyDaysNewestFirst() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        #expect(f.log.all(now: f.now).isEmpty && f.logs.lines.isEmpty)
        // Appended in the order they happened; read newest first, the later of two at one time first.
        try f.log.append([f.record("old", ago: 29 * 86_400), f.record("a"), f.record("b")], now: f.now)
        try f.log.append([f.record("c")], now: f.now)
        #expect(f.log.all(now: f.now).map(\.path) == ["/p/c", "/p/b", "/p/a", "/p/old"])
        #expect(try FileManager.default.attributesOfItem(atPath: f.file.path)[.posixPermissions] as? Int == 0o600)
        // Thirty days: dropped when read, and from the file at the next write.
        let later = f.now.addingTimeInterval(86_400 + 1)
        #expect(f.log.all(now: later).map(\.path) == ["/p/c", "/p/b", "/p/a"])
        #expect(f.log.all(now: f.now.addingTimeInterval(CleanupLog.keptFor)).count == 3)
        #expect(f.log.all(now: f.now.addingTimeInterval(CleanupLog.keptFor + 1)).isEmpty)
        try f.log.append([], now: later)
        #expect(f.log.all(now: f.now).count == 3)
        // Two hundred: the oldest go.
        try f.log.append((0..<250).map { f.record("n\($0)") }, now: f.now)
        let all = f.log.all(now: f.now)
        #expect(all.count == CleanupLog.maxRecords && all.first?.path == "/p/n249" && all.last?.path == "/p/n50")
        #expect(f.log.stored() == .records(all))
    }

    @Test func aRecordIsReplacedByItsId() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let trashed = f.record("a")
        try f.log.append([trashed, f.record("b")], now: f.now)
        let restored = CleanupRecord(
            id: trashed.id, at: trashed.at, path: trashed.path, bytes: 10, cleanupClass: "buildFolder", outcome: .restored, note: "back",
            automatic: true)
        try f.log.replace(restored, now: f.now)
        #expect(f.log.all(now: f.now).map(\.outcome) == [.trashed, .restored])
        // An id the log does not hold changes nothing.
        try f.log.replace(f.record("stranger"), now: f.now)
        #expect(f.log.all(now: f.now).map(\.path) == ["/p/b", "/p/a"])
    }

    @Test func overLongTextIsCutAndARecordIsNeverLostForIt() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        func made(path: String = "/p/x", trash: String? = nil, note: String = "n", kind: String = "buildFolder", bytes: Int64 = 1) -> CleanupRecord {
            CleanupRecord(at: f.now, path: path, bytes: bytes, cleanupClass: kind, outcome: .trashed, trashPath: trash, note: note, automatic: false)
        }
        let long = String(repeating: "x", count: 5_000)
        try f.log.append([
            made(path: "/" + long, trash: "/t/kept"), made(path: "/long-trash", trash: "/" + long),
            made(path: "/long-note", note: String(repeating: "é", count: 5_000)), made(path: "/long-class", kind: long), made(path: "/negative", bytes: -1),
        ], now: f.now)
        let all = f.log.all(now: f.now)
        #expect(all.count == 5)
        #expect(all.allSatisfy { $0.path.utf8.count <= CleanupLog.maxPathBytes && $0.note.utf8.count <= CleanupLog.maxNoteBytes })
        #expect(all[4].path.hasPrefix("/xxx") && all[4].path.hasSuffix("…") && all[4].trashPath == "/t/kept")
        // A Trash path that does not fit is not kept cut: a cut one would name something else.
        #expect(all[3].path == "/long-trash" && all[3].trashPath == nil)
        #expect(all[2].note.hasSuffix("…") && all[1].cleanupClass.utf8.count <= CleanupLog.maxClassBytes && all[0].bytes == 0)
        // The same holds for a record put in another's place.
        try f.log.replace(CleanupRecord(
            id: all[0].id, at: f.now, path: "/negative", bytes: 1, cleanupClass: "x", outcome: .restored, note: long, automatic: false), now: f.now)
        #expect(f.log.all(now: f.now)[0].note.utf8.count == CleanupLog.maxNoteBytes)
        // A full log of the longest records, every byte of them escaped, is still read back.
        let worst = String(repeating: "\u{1}", count: CleanupLog.maxPathBytes - 1)
        try f.log.append((0..<CleanupLog.maxRecords).map { _ in
            made(path: "/" + worst, trash: "/" + worst, note: String(repeating: "\u{1}", count: CleanupLog.maxNoteBytes), kind: String(repeating: "\u{1}", count: CleanupLog.maxClassBytes))
        }, now: f.now)
        #expect(try Data(contentsOf: f.file).count <= CleanupLog.maxFileBytes)
        #expect(f.log.all(now: f.now).count == CleanupLog.maxRecords && f.log.stored() != .damaged)
    }

    @Test func aCutPathKeepsItsLeafAndIsNeverRestorable() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        func made(_ path: String, trash: String? = "/t/kept", restorable: Bool? = true, branch: String? = nil) -> CleanupRecord {
            CleanupRecord(
                at: f.now, path: path, bytes: 1, cleanupClass: "buildFolder", outcome: .trashed, trashPath: trash, note: "n", automatic: true,
                restorable: restorable, mergedInto: branch, trashIdentity: .init(device: 1, inode: 2))
        }
        let long = "/Users/someone/" + String(repeating: "é", count: 1_000) + "/node_modules"
        try f.log.append([
            made(long), made("/whole"), made("/no-trash", trash: "/" + String(repeating: "x", count: 2_000)), made("/older", restorable: nil),
            made("/branch", branch: "main"), made("/long-branch", branch: String(repeating: "b", count: CleanupLog.maxBranchBytes + 1)),
        ], now: f.now)
        let all = f.log.all(now: f.now)
        let cut = try #require(all.first { $0.path.hasPrefix("/Users/someone/") })
        // The real cut: its start, "…", then the leaf, within the limit.
        #expect(cut.path.utf8.count <= CleanupLog.maxPathBytes && cut.path.hasSuffix("…/node_modules") && cut.restorable == false)
        #expect(all.first { $0.path == "/whole" }?.restorable == true)
        #expect(all.first { $0.path == "/no-trash" }?.restorable == false)
        // A Trash path too long to keep takes the folder's identity with it; a kept one keeps it.
        #expect(all.first { $0.path == "/no-trash" }?.trashIdentity == nil)
        #expect(all.first { $0.path == "/whole" }?.trashIdentity == .init(device: 1, inode: 2))
        #expect(all.first { $0.path == "/older" }?.restorable == nil)
        #expect(all.first { $0.path == "/branch" }?.mergedInto == "main")
        #expect(all.first { $0.path == "/long-branch" }?.mergedInto == nil)
        // A display path is never stored.
        try f.log.append([made("/Users/someone/a").shown(home: "/Users/someone")], now: f.now)
        #expect(f.log.all(now: f.now).allSatisfy { $0.displayPath == nil })
        // A short limit still keeps a leaf, itself cut to half the budget.
        #expect(HousekeepingWire.cutKeepingLeaf("/a/b", maxBytes: 10) == "/a/b")
        let tiny = HousekeepingWire.cutKeepingLeaf("/" + String(repeating: "a", count: 40) + "/" + String(repeating: "z", count: 40), maxBytes: 30)
        #expect(tiny.utf8.count <= 30 && tiny.hasPrefix("/aaa") && tiny.contains("…/zzz") && tiny.hasSuffix("…"))
    }

    @Test func aStoredBranchOverTheLimitIsNotTheLogsOwn() {
        let record = CleanupRecord(
            at: Date(), path: "/w", bytes: 1, cleanupClass: "appWorktree", outcome: .removedByGit, note: "n", automatic: true,
            mergedInto: String(repeating: "b", count: CleanupLog.maxBranchBytes + 1))
        #expect(!CleanupLog.isValid(record))
        #expect(CleanupLog.isValid(CleanupLog.fitted(record)))
    }

    @Test func storedRecordsThatAreNotTheLogsOwnAreDropped() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        func made(path: String = "/p/x", trash: String? = nil, note: String = "n", kind: String = "buildFolder", bytes: Int64 = 1) -> CleanupRecord {
            CleanupRecord(at: f.now, path: path, bytes: bytes, cleanupClass: kind, outcome: .deleted, trashPath: trash, note: note, automatic: false)
        }
        // Written by something else: paths that are not absolute, text over the limits, a negative size.
        let long = String(repeating: "x", count: CleanupLog.maxPathBytes)
        let bad = [
            made(path: "relative"), made(path: ""), made(path: "/" + long), made(trash: "~/.Trash/x"), made(trash: "/" + long),
            made(note: long), made(kind: long), made(bytes: -1),
        ]
        try JSONEncoder().encode(bad + [made(path: "/ok", trash: "/t/ok")]).write(to: f.file)
        #expect(f.log.all(now: f.now).map(\.path) == ["/ok"])
        // A path that is not absolute is not made one by cutting: it is still dropped when appended.
        try f.log.append([made(path: "relative")], now: f.now)
        #expect(f.log.all(now: f.now).map(\.path) == ["/ok"])
    }

    @Test func theLogIsOnlyWrittenIntoAPrivateFolderOfTheUsers() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        chmod(f.folder.path, 0o755)
        #expect(throws: HostPathsError.insecureDirectory(f.folder.path)) { try f.log.append([f.record("a")], now: f.now) }
        #expect(!FileManager.default.fileExists(atPath: f.file.path))
        chmod(f.folder.path, 0o700)
        // An append of nothing proves the log can be written, and writes an empty one.
        try f.log.append([], now: f.now)
        #expect(try Data(contentsOf: f.file) == Data("[]".utf8))
    }

    @Test func anUnreadableLogReadsAsEmptyAndIsNotOverwrittenBlindly() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        // Damaged: not this log's JSON, or far too large. Read as empty, said, and kept aside at the next write.
        for damaged in [Data("{ not the log".utf8), Data(count: CleanupLog.maxFileBytes + 1)] {
            try damaged.write(to: f.file)
            #expect(f.log.stored() == .damaged && f.log.all(now: f.now).isEmpty)
            #expect(f.logs.lines.last == "host: the cleanup log could not be read; it shows as empty")
            try f.log.append([f.record("a")], now: f.now)
            #expect(try Data(contentsOf: URL(fileURLWithPath: f.file.path + ".damaged")) == damaged)
            #expect(f.logs.lines.last == "host: the cleanup log was damaged; it was kept as cleanup-log.json.damaged")
            #expect(f.log.all(now: f.now).map(\.path) == ["/p/a"])
        }
        // It cannot be moved aside (something that is not empty is there): nothing is written.
        try FileManager.default.removeItem(atPath: f.file.path + ".damaged")
        try FileManager.default.createDirectory(atPath: f.file.path + ".damaged/held", withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: f.file)
        #expect(throws: HostPathsError.writeFailed(f.file.path)) { try f.log.append([f.record("b")], now: f.now) }
        #expect(try Data(contentsOf: f.file) == Data("broken".utf8))

        // Not the user's own regular file: a link (never followed), a folder. Refused both ways.
        let precious = f.folder.appendingPathComponent("precious.json")
        try JSONEncoder().encode([f.record("theirs")]).write(to: precious)
        let before = try Data(contentsOf: precious)
        try FileManager.default.removeItem(at: f.file)
        try FileManager.default.createSymbolicLink(at: f.file, withDestinationURL: precious)
        #expect(f.log.stored() == .refused && f.log.all(now: f.now).isEmpty)
        #expect(throws: HostPathsError.refusedFile(f.file.path)) { try f.log.append([f.record("c")], now: f.now) }
        #expect(throws: HostPathsError.refusedFile(f.file.path)) { try f.log.replace(f.record("c"), now: f.now) }
        #expect(try Data(contentsOf: precious) == before)
        try FileManager.default.removeItem(at: f.file)
        try FileManager.default.createDirectory(at: f.file, withIntermediateDirectories: true)
        #expect(f.log.stored() == .refused)
        #expect(throws: HostPathsError.refusedFile(f.file.path)) { try f.log.append([f.record("d")], now: f.now) }
        // The default logger takes a line and keeps nothing.
        #expect(CleanupLog(file: f.file).all(now: f.now).isEmpty)
    }
}

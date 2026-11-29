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
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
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

    @Test func recordsThatCouldNotBeShownOrRestoredSafelyAreDropped() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        func made(path: String = "/p/x", trash: String? = nil, note: String = "n", kind: String = "buildFolder", bytes: Int64 = 1) -> CleanupRecord {
            CleanupRecord(at: f.now, path: path, bytes: bytes, cleanupClass: kind, outcome: .deleted, trashPath: trash, note: note, automatic: false)
        }
        let long = String(repeating: "x", count: CleanupLog.maxPathBytes)
        let bad = [
            made(path: "relative"), made(path: ""), made(path: "/" + long), made(trash: "~/.Trash/x"), made(trash: "/" + long),
            made(note: String(repeating: "é", count: CleanupLog.maxNoteBytes)), made(kind: long), made(bytes: -1),
        ]
        try f.log.append(bad + [made(path: "/ok", trash: "/t/ok")], now: f.now)
        #expect(f.log.all(now: f.now).map(\.path) == ["/ok"])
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

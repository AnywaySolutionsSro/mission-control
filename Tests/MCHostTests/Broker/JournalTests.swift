import Darwin
import Foundation
import Synchronization
import Testing
@testable import MCHost

/// Real files in a temporary folder, with failures a test switches on (a full disk).
final class FaultyJournalFiles: JournalFiles {
    private struct Faults {
        var append: Int32?
        var tornBytes: Int?
        var create: Int32?
        var remove: Int32?
        var read: Int32?
    }

    private let system = SystemJournalFiles()
    private let faults = Mutex(Faults())

    func failAppends(with code: Int32?) { faults.withLock { $0.append = code } }
    /// A failing append first writes this many bytes of its record: a torn line.
    func tearAppends(after bytes: Int?) { faults.withLock { $0.tornBytes = bytes } }
    func failCreates(with code: Int32?) { faults.withLock { $0.create = code } }
    func failRemoves(with code: Int32?) { faults.withLock { $0.remove = code } }
    func failReads(with code: Int32?) { faults.withLock { $0.read = code } }

    func prepare(_ directory: URL) throws(JournalFailure) { try system.prepare(directory) }
    func list(_ directory: URL) throws(JournalFailure) -> [String] { try system.list(directory) }

    func create(_ file: URL) throws(JournalFailure) {
        if let code = faults.withLock({ $0.create }) { throw .io(errno: code) }
        try system.create(file)
    }

    func append(_ data: Data, to file: URL) throws(JournalFailure) {
        let (code, torn) = faults.withLock { ($0.append, $0.tornBytes) }
        guard let code else { return try system.append(data, to: file) }
        if let torn { try system.append(data.prefix(torn), to: file) }
        throw .io(errno: code)
    }

    func read(_ file: URL, limit: Int) throws(JournalFailure) -> Data {
        if let code = faults.withLock({ $0.read }) { throw .io(errno: code) }
        return try system.read(file, limit: limit)
    }

    func remove(_ file: URL) throws(JournalFailure) {
        if let code = faults.withLock({ $0.remove }) { throw .io(errno: code) }
        try system.remove(file)
    }
}

/// One session's journal folder inside a temporary directory.
struct JournalFixture {
    static let sessionId = "0e8a2c1d-aaaa-bbbb-cccc-1234567890ab"
    static let now = Date(timeIntervalSince1970: 1_796_000_000)
    static let crashed = AgentExit(status: nil, signal: SIGSEGV, reason: .crashed, stderrTail: "boom \"quoted\"")

    let temp: TempDir
    let directory: URL
    let files = FaultyJournalFiles()

    init() throws {
        temp = try TempDir()
        directory = temp.file(Self.sessionId)
    }

    func make(limits: JournalLimits = .init(), ephemeralPrefixes: [Data] = []) throws(JournalFailure) -> Journal {
        try Journal(directory: directory, limits: limits, ephemeralPrefixes: ephemeralPrefixes, files: files) { Self.now }
    }

    /// A journal of `count` 40-byte agent lines in 256-byte segments (two records each).
    func filled(_ count: Int = 50, limits: JournalLimits = .init(segmentBytes: 256)) throws(JournalFailure) -> Journal {
        var journal = try make(limits: limits)
        for _ in 0..<count { _ = try journal.append(.agentToHost, line: Self.line(40), id: nil) }
        return journal
    }

    static func line(_ bytes: Int) -> Data { Data(repeating: UInt8(ascii: "x"), count: bytes) }

    /// The bytes one record takes on disk.
    static func cost(_ record: JournalRecord) throws -> Int {
        try BrokerLine.encode(JournalEntry.record(record), maxBytes: .max).count
    }

    func names(_ stream: JournalStream? = nil) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted().filter { name in
            guard let stream else { return true }
            return JournalFileName(name)?.stream == stream
        }
    }

    func file(_ name: String) -> URL { directory.appendingPathComponent(name) }

    func modes() throws -> [String] {
        try ([directory] + names().map(file)).map { String(TempDir.mode($0), radix: 8) }
    }
}

@Suite struct JournalTests {
    let fixture: JournalFixture

    init() throws { fixture = try JournalFixture() }

    @Test func sequenceNumbersOnlyGrowAcrossSegmentsAndReopens() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.make(limits: .init(segmentBytes: 256))
        #expect(journal.lastSeq == 0)
        #expect(journal.firstSeq == 1)
        let seqs = try (0..<50).map { _ in try journal.append(.agentToHost, line: JournalFixture.line(40), id: nil).seq }
        #expect(seqs == Array(1...50))
        #expect(try fixture.names(.essential).count == 25)
        var reopened = try fixture.make(limits: .init(segmentBytes: 256))
        #expect(reopened.lastSeq == 50)
        #expect(reopened.firstSeq == 1)
        #expect(reopened.essentialBytes == journal.essentialBytes)
        #expect(try reopened.append(.hostToAgent, line: JournalFixture.line(1), id: nil).seq == 51)
        #expect(try reopened.records(after: nil).records.map(\.seq) == Array(1...51))
    }

    @Test func filesAreOwnerOnly() throws {
        defer { fixture.temp.cleanUp() }
        _ = try fixture.filled(10)
        let fileCount = try fixture.names().count
        #expect(fileCount == 5)
        #expect(try fixture.modes() == ["700"] + Array(repeating: "600", count: fileCount))
    }

    @Test func aGroupReadableFolderIsRefused() throws {
        defer { fixture.temp.cleanUp() }
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: false)
        chmod(fixture.directory.path, 0o750)
        #expect(throws: JournalFailure.insecureDirectory) { try fixture.make() }
        chmod(fixture.directory.path, 0o700)
        #expect(throws: Never.self) { try fixture.make() }
    }

    @Test func aFolderThatIsALinkOrHasNoParentIsRefused() throws {
        defer { fixture.temp.cleanUp() }
        let real = fixture.temp.file("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: fixture.directory, withDestinationURL: real)
        #expect(throws: JournalFailure.insecureDirectory) { try fixture.make() }
        let orphan = fixture.temp.file("missing/child")
        #expect(throws: JournalFailure.io(errno: ENOENT)) {
            try Journal(directory: orphan, limits: .init(), ephemeralPrefixes: [], files: fixture.files) { JournalFixture.now }
        }
    }

    @Test func replayAfterNReturnsExactlyTheRest() throws {
        defer { fixture.temp.cleanUp() }
        let journal = try fixture.filled()
        let rest = try journal.records(after: 30)
        #expect(rest.records.map(\.seq) == Array(31...50))
        #expect(rest.gaps.isEmpty)
        #expect(try journal.records(after: 50).records.isEmpty)
        #expect(try journal.records(after: 99).gaps.isEmpty)
        #expect(try journal.records(after: -5).records.count == 50)
    }

    @Test func aRecordComesBackExactlyAsItWasJournaled() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.make()
        let hostile = Data([0xFF, 0x00, 0x0A, 0x22, 0x5C]) + Data("{\"type\":\"x\"}\n".utf8)
        let writeId = UUID()
        let first = try journal.append(.agentToHost, line: hostile, id: nil)
        let second = try journal.append(.hostToAgent, line: Data(), id: writeId)
        #expect(first == JournalRecord(seq: 1, direction: .agentToHost, at: JournalFixture.now, id: nil, line: hostile))
        #expect(second.id == writeId)
        #expect(try journal.records(after: nil).records == [first, second])
    }

    @Test func aRepeatedWriteIdIsRemembered() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.make()
        let (writeId, answer) = (UUID(), Data(#"{"behavior":"allow"}"#.utf8))
        _ = try journal.append(.agentToHost, line: JournalFixture.line(10), id: nil)
        let first = try journal.append(.hostToAgent, line: answer, id: writeId)
        #expect(journal.contains(writeId: writeId) == first.seq)
        #expect(journal.contains(writeId: UUID()) == nil)
        // The same write again is refused and nothing is written: the agent gets one answer.
        #expect(throws: JournalFailure.duplicateWrite(seq: 2)) { try journal.append(.hostToAgent, line: answer, id: writeId) }
        #expect(throws: JournalFailure.duplicateWrite(seq: 2)) { try journal.append(.hostToAgent, line: Data("other".utf8), id: writeId) }
        #expect(journal.lastSeq == 2)
        #expect(try journal.records(after: nil).records.count == 2)
        var reopened = try fixture.make()
        #expect(reopened.contains(writeId: writeId) == 2)
        #expect(throws: JournalFailure.duplicateWrite(seq: 2)) { try reopened.append(.hostToAgent, line: answer, id: writeId) }
        #expect(try reopened.append(.hostToAgent, line: answer, id: UUID()).seq == 3)
    }

    @Test func onlyTheNewestWriteIdsAreRemembered() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.make()
        let ids = (0...Journal.maxWriteIds).map { _ in UUID() }
        for id in ids { _ = try journal.append(.hostToAgent, line: Data(), id: id) }
        #expect(journal.contains(writeId: ids[0]) == nil)
        #expect(journal.contains(writeId: ids[1]) == 2)
        #expect(journal.contains(writeId: ids[Journal.maxWriteIds]) == Int64(Journal.maxWriteIds) + 1)
    }

    @Test func theEssentialCapRefusesInsteadOfDropping() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.make(limits: .init(essentialBytes: 1_000))
        #expect(throws: JournalFailure.full) {
            for _ in 0..<100 { _ = try journal.append(.agentToHost, line: JournalFixture.line(100), id: nil) }
        }
        let kept = try journal.records(after: nil)
        #expect(kept.gaps.isEmpty)       // nothing was thrown away to make room
        #expect(kept.records.map(\.seq) == Array(1...journal.lastSeq))
        #expect(journal.essentialBytes <= 1_000)
        #expect(journal.lastSeq > 1)
        try journal.finish(JournalFixture.crashed)             // the exit is always journaled
        #expect(journal.exit == JournalFixture.crashed)
    }

    @Test func aFullJournalStillTakesWhatTheHostWritesUpToAReserve() throws {
        defer { fixture.temp.cleanUp() }
        let limits = JournalLimits(segmentBytes: 512, essentialBytes: 1_000)
        var journal = try fixture.make(limits: limits)
        #expect(throws: JournalFailure.full) {
            for _ in 0..<100 { _ = try journal.append(.agentToHost, line: JournalFixture.line(100), id: nil) }
        }
        let atTheCap = journal.lastSeq
        // An interrupt and an approval answer get through; the agent's output still does not.
        var accepted = 0
        #expect(throws: JournalFailure.full) {
            for _ in 0..<100 {
                _ = try journal.append(.hostToAgent, line: JournalFixture.line(100), id: UUID())
                accepted += 1
            }
        }
        #expect(accepted >= 2)
        #expect(journal.essentialBytes > 1_000)
        #expect(journal.essentialBytes <= 1_000 + 512)          // the reserve is one segment, no more
        #expect(throws: JournalFailure.full) { try journal.append(.agentToHost, line: Data(), id: nil) }
        let all = try journal.records(after: nil)
        #expect(all.records.map(\.seq) == Array(1...(atTheCap + Int64(accepted))))
        #expect(all.gaps.isEmpty)
        #expect(try fixture.make(limits: limits).lastSeq == journal.lastSeq)
    }

    @Test func theNumbersEndBeforeTheyCanOverflow() throws {
        defer { fixture.temp.cleanUp() }
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        // An empty file named so says that every number below it is used.
        try Data().write(to: fixture.file(JournalFileName(stream: .essential, seq: JournalFileName.maxSeq - 1).name))
        var journal = try fixture.make()
        #expect(journal.lastSeq == JournalFileName.maxSeq - 2)
        #expect(try journal.append(.agentToHost, line: Data(), id: nil).seq == JournalFileName.maxSeq - 1)
        #expect(throws: JournalFailure.full) { try journal.append(.hostToAgent, line: Data(), id: nil) }
        try journal.finish(JournalFixture.crashed)             // the last number is the exit's
        #expect(journal.lastSeq == JournalFileName.maxSeq)
        #expect(JournalReader.read(directory: fixture.directory, limits: .init())?.exit == JournalFixture.crashed)
    }

    @Test func anyNumberCanBeAskedFor() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(6)
        let beyond: [Int64] = [.max, .max - 1, 7, 6]
        for after in beyond {
            let rest = try journal.records(after: after)
            #expect(rest.records.isEmpty)
            #expect(rest.gaps.isEmpty)
        }
        #expect(try journal.records(after: .min).records.count == 6)
        journal.pin(through: .min)
        journal.pin(through: .max)
        #expect(journal.checkpoint(through: .min).isEmpty)
        #expect(journal.checkpoint(through: .max).isEmpty)       // everything is pinned
        #expect(try journal.records(after: nil).records.count == 6)
    }

    @Test func aFullDiskFailsTheAppendAndLeavesTheJournalReadable() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(3)
        fixture.files.failAppends(with: ENOSPC)
        #expect(throws: JournalFailure.io(errno: ENOSPC)) { try journal.append(.agentToHost, line: JournalFixture.line(10), id: nil) }
        #expect(journal.lastSeq == 3)
        #expect(try journal.records(after: nil).records.map(\.seq) == [1, 2, 3])
        fixture.files.failAppends(with: nil)
        #expect(try journal.append(.agentToHost, line: JournalFixture.line(10), id: nil).seq == journal.lastSeq)      // no seq was burned
        #expect(journal.lastSeq == 4)
    }

    @Test func aHalfWrittenRecordNeverCorruptsTheNextOne() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(3)
        fixture.files.failAppends(with: ENOSPC)
        fixture.files.tearAppends(after: 20)
        // The first failure tears seq 3's segment after a record; the second tears a new, empty one.
        #expect(throws: JournalFailure.io(errno: ENOSPC)) { try journal.append(.agentToHost, line: JournalFixture.line(40), id: nil) }
        #expect(throws: JournalFailure.io(errno: ENOSPC)) { try journal.append(.agentToHost, line: JournalFixture.line(40), id: nil) }
        fixture.files.failAppends(with: nil)
        _ = try journal.append(.agentToHost, line: JournalFixture.line(40), id: nil)
        fixture.files.failAppends(with: ENOSPC)
        #expect(throws: JournalFailure.io(errno: ENOSPC)) { try journal.append(.agentToHost, line: JournalFixture.line(40), id: nil) }
        fixture.files.failAppends(with: nil)
        _ = try journal.append(.agentToHost, line: JournalFixture.line(40), id: nil)
        let all = try journal.records(after: nil)
        #expect(all.records.map(\.seq) == [1, 2, 3, 4, 5])
        #expect(all.gaps.isEmpty)
        let reopened = try fixture.make()
        #expect(reopened.lastSeq == 5)
        #expect(JournalReader.read(directory: fixture.directory, limits: .init())?.records.map(\.seq) == [1, 2, 3, 4, 5])
    }

    @Test func aSegmentThatCannotBeCreatedFailsTheAppend() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.make()
        fixture.files.failCreates(with: EDQUOT)
        #expect(throws: JournalFailure.io(errno: EDQUOT)) { try journal.append(.agentToHost, line: Data(), id: nil) }
        fixture.files.failCreates(with: nil)
        #expect(try journal.append(.agentToHost, line: Data(), id: nil).seq == 1)
    }

    @Test func aLineOverTheLimitIsRefused() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.make(limits: .init(maxLineBytes: 64))
        #expect(throws: JournalFailure.lineTooLarge(bytes: 65)) {
            try journal.append(.agentToHost, line: JournalFixture.line(65), id: nil)
        }
        #expect(try journal.append(.agentToHost, line: JournalFixture.line(64), id: nil).seq == 1)
    }

    @Test func aFinishedJournalTakesNothingMore() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(2)
        #expect(journal.exit == nil)
        try journal.finish(JournalFixture.crashed)
        #expect(journal.lastSeq == 3)
        #expect(throws: JournalFailure.finished) { try journal.append(.agentToHost, line: Data(), id: nil) }
        try journal.finish(AgentExit(status: 0, signal: nil, reason: .requested, stderrTail: ""))
        #expect(journal.exit == JournalFixture.crashed)
        let all = try journal.records(after: nil)
        #expect(all.records.map(\.seq) == [1, 2])
        #expect(all.gaps.isEmpty)        // the exit's own number is not a missing record
        #expect(try journal.records(after: 3).gaps.isEmpty)
        var reopened = try fixture.make()
        #expect(reopened.exit == JournalFixture.crashed)
        #expect(reopened.lastSeq == 3)
        #expect(throws: JournalFailure.finished) { try reopened.append(.agentToHost, line: Data(), id: nil) }
    }

    @Test func anExitThatCannotBeWrittenIsNotRecorded() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.make(limits: .init(maxLineBytes: 0))
        for _ in 0..<2 { _ = try journal.append(.agentToHost, line: Data(), id: nil) }
        fixture.files.failAppends(with: ENOSPC)
        #expect(throws: JournalFailure.io(errno: ENOSPC)) { try journal.finish(JournalFixture.crashed) }
        #expect(journal.exit == nil)
        #expect(journal.lastSeq == 2)
        fixture.files.failAppends(with: nil)
        try journal.finish(JournalFixture.crashed)
        #expect(journal.lastSeq == 3)
    }

    @Test func anEndlessStderrTailIsCutSoTheExitAlwaysFits() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.make(limits: .init(maxLineBytes: 0))
        // The worst text for JSON: every byte becomes six, and one character is many bytes.
        let endless = String(repeating: "\u{1}", count: 200_000) + "e" + String(repeating: "\u{301}", count: 200_000)
        try journal.finish(AgentExit(status: 1, signal: nil, reason: .crashed, stderrTail: endless))
        #expect(journal.exit?.stderrTail.utf8.count == AgentExit.maxStderrTail)
        #expect(JournalReader.read(directory: fixture.directory, limits: .init(maxLineBytes: 0))?.exit == journal.exit)
        #expect(try fixture.make(limits: .init(maxLineBytes: 0)).exit == journal.exit)
    }

    @Test func aDamagedJournalIsNeverServedOrContinued() throws {
        defer { fixture.temp.cleanUp() }
        let journal = try fixture.filled(6)
        let second = fixture.file(try fixture.names(.essential)[1])
        let content = try Data(contentsOf: second)
        try (Data("garbage\n".utf8) + content).write(to: second)
        #expect(throws: JournalFailure.damaged(seq: 3)) { try journal.records(after: nil) }
        #expect(throws: JournalFailure.damaged(seq: 3)) { try fixture.make() }
    }

    @Test func aSegmentThatCannotBeReadFailsTheReplay() throws {
        defer { fixture.temp.cleanUp() }
        let journal = try fixture.filled(4)
        fixture.files.failReads(with: EIO)
        #expect(throws: JournalFailure.io(errno: EIO)) { try journal.records(after: nil) }
        #expect(throws: JournalFailure.io(errno: EIO)) { try fixture.make() }
    }

    @Test func otherFilesInTheFolderAreLeftAlone() throws {
        defer { fixture.temp.cleanUp() }
        _ = try fixture.filled(2)
        for name in ["meta.json", "journal-1.jsonl", "journal-0000000000000000000.jsonl", "notes-0000000000000000001.jsonl"] {
            try Data("junk\n".utf8).write(to: fixture.file(name))
        }
        let reopened = try fixture.make()
        #expect(reopened.lastSeq == 2)
        #expect(try reopened.records(after: nil).records.count == 2)
    }
}

@Suite struct SystemJournalFilesTests {
    let temp: TempDir
    let files = SystemJournalFiles()

    init() throws { temp = try TempDir() }

    @Test func aWriteGoesOnUntilEverythingIsWritten() {
        let data = Data("0123456789".utf8)
        let written = Mutex(Data())
        let interrupted = Mutex(false)
        let code = SystemJournalFiles.writeAll(data) { chunk in
            guard interrupted.withLock({ $0 }) else {
                interrupted.withLock { $0 = true }
                errno = EINTR
                return -1
            }
            written.withLock { $0.append(contentsOf: chunk.prefix(3)) }
            return min(3, chunk.count)
        }
        #expect(code == 0)
        #expect(written.withLock { $0 } == data)
        #expect(SystemJournalFiles.writeAll(Data()) { _ in -1 } == 0)
    }

    @Test func aFailedWriteReportsWhy() {
        #expect(SystemJournalFiles.writeAll(Data("abc".utf8)) { _ in errno = ENOSPC; return -1 } == ENOSPC)
        #expect(SystemJournalFiles.writeAll(Data("abc".utf8)) { _ in 0 } == EIO)
        #expect(throws: JournalFailure.io(errno: ENOSPC)) { try SystemJournalFiles.check(ENOSPC) }
        #expect(throws: Never.self) { try SystemJournalFiles.check(0) }
    }

    @Test func aReadGoesOnUntilTheLimitOrTheEnd() throws {
        let source = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0) })
        let position = Mutex(0)
        let interrupted = Mutex(false)
        let reader: (UnsafeMutableRawBufferPointer) -> Int = { buffer in
            guard interrupted.withLock({ $0 }) else {
                interrupted.withLock { $0 = true }
                errno = EINTR
                return -1
            }
            return position.withLock { offset in
                let count = min(buffer.count, 1_000, source.count - offset)
                buffer.copyBytes(from: source[offset..<(offset + count)])
                offset += count
                return count
            }
        }
        #expect(try SystemJournalFiles.readAll(limit: 150_000, using: reader) == source.prefix(150_000))
        #expect(try SystemJournalFiles.readAll(limit: 1_000_000, using: reader) == source.suffix(50_000))
        #expect(try SystemJournalFiles.readAll(limit: 0) { _ in -1 }.isEmpty)
        #expect(throws: JournalFailure.io(errno: EIO)) {
            try SystemJournalFiles.readAll(limit: 10) { _ in errno = EIO; return -1 }
        }
    }

    @Test func aFileIsCreatedEmptyAndAppendedTo() throws {
        defer { temp.cleanUp() }
        let file = temp.file("a.jsonl")
        try Data("old".utf8).write(to: file)
        chmod(file.path, 0o644)
        try files.create(file)
        #expect(TempDir.mode(file) == 0o600)
        try files.append(Data("one\n".utf8), to: file)
        try files.append(Data("two\n".utf8), to: file)
        #expect(try files.read(file, limit: 100) == Data("one\ntwo\n".utf8))
        #expect(try files.read(file, limit: 5) == Data("one\nt".utf8))
        #expect(try files.read(file, limit: 0).isEmpty)
        #expect(try files.read(file, limit: -1).isEmpty)
        #expect(try files.list(temp.url) == ["a.jsonl"])
        try files.remove(file)
        #expect(try files.list(temp.url).isEmpty)
    }

    @Test func missingFilesAreErrors() {
        defer { temp.cleanUp() }
        let missing = temp.file("missing.jsonl")
        #expect(throws: JournalFailure.io(errno: ENOENT)) { try files.append(Data("x".utf8), to: missing) }
        #expect(throws: JournalFailure.io(errno: ENOENT)) { try files.read(missing, limit: 10) }
        #expect(throws: JournalFailure.io(errno: ENOENT)) { try files.remove(missing) }
        #expect(throws: JournalFailure.io(errno: ENOENT)) { try files.list(missing) }
        #expect(throws: JournalFailure.io(errno: ENOENT)) { try files.create(temp.file("no/such.jsonl")) }
    }

    @Test func linksAndFoldersAreNeverReadOrWritten() throws {
        defer { temp.cleanUp() }
        let target = temp.file("target")
        try Data("secret".utf8).write(to: target)
        let link = temp.file("link.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: JournalFailure.io(errno: ELOOP)) { try files.read(link, limit: 10) }
        #expect(throws: JournalFailure.io(errno: ELOOP)) { try files.append(Data("x".utf8), to: link) }
        #expect(throws: JournalFailure.io(errno: ELOOP)) { try files.create(link) }
        #expect(throws: JournalFailure.io(errno: EFTYPE)) { try files.read(temp.url, limit: 10) }
        #expect(throws: JournalFailure.io(errno: EFTYPE)) { try files.create(URL(fileURLWithPath: "/dev/null")) }
        #expect(throws: JournalFailure.io(errno: EISDIR)) { try files.create(temp.url) }
        #expect(try Data(contentsOf: target) == Data("secret".utf8))
    }

    @Test func onlyAPrivateFolderOfOursPasses() throws {
        defer { temp.cleanUp() }
        let folder = temp.file("j")
        try files.prepare(folder)
        try files.prepare(folder)
        #expect(TempDir.mode(folder) == 0o700)
        #expect(SystemJournalFiles.isPrivateDirectory(folder.path))
        chmod(folder.path, 0o701)
        #expect(!SystemJournalFiles.isPrivateDirectory(folder.path))
        #expect(!SystemJournalFiles.isPrivateDirectory(temp.file("none").path))
        let file = temp.file("f")
        try Data().write(to: file)
        chmod(file.path, 0o600)
        #expect(!SystemJournalFiles.isPrivateDirectory(file.path))
        #expect(!SystemJournalFiles.isPrivateDirectory("/private/var/root"))
    }
}

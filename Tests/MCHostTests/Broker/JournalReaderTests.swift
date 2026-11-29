import Darwin
import Foundation
import Testing
@testable import MCHost

@Suite struct JournalReaderTests {
    let fixture: JournalFixture

    init() throws { fixture = try JournalFixture() }

    private func read(_ limits: JournalLimits = .init()) -> TransportReplay? {
        JournalReader.read(directory: fixture.directory, limits: limits)
    }

    private func segment(_ index: Int) throws -> URL {
        fixture.file(try fixture.names(.essential)[index])
    }

    @Test func aDeadBrokersJournalReadsBackWhole() throws {
        defer { fixture.temp.cleanUp() }
        let journal = try fixture.filled(7)
        let replay = try #require(read())
        #expect(replay.records == (try journal.records(after: nil).records))
        #expect(replay.gaps.isEmpty)
        #expect(replay.exit == nil)
    }

    @Test func aTornLastLineIsIgnoredByTheReader() throws {
        defer { fixture.temp.cleanUp() }
        _ = try fixture.filled(7)
        let last = try segment(3)
        let content = try Data(contentsOf: last)
        try content.prefix(content.count - 9).write(to: last)
        let replay = try #require(read())
        #expect(replay.records.map(\.seq) == Array(1...6))
        #expect(replay.gaps.isEmpty)
        // A broker that opens it again writes seq 7 anew: nobody ever saw the torn one.
        var reopened = try fixture.make()
        #expect(try reopened.append(.agentToHost, line: Data(), id: nil).seq == 7)
    }

    @Test func aCorruptMiddleRecordEndsTheReplayThereAsAGap() throws {
        defer { fixture.temp.cleanUp() }
        _ = try fixture.filled(10)
        let second = try segment(1)
        let lines = try Data(contentsOf: second).split(separator: 0x0A)
        try (lines[0] + Data("\n{\"seq\":4,\"dir\":\"sideways\"}\n".utf8)).write(to: second)
        let replay = try #require(read())
        #expect(replay.records.map(\.seq) == [1, 2, 3])
        #expect(replay.gaps == [4...10])
    }

    @Test func aSegmentWithNothingReadableIsAGapFromItsName() throws {
        defer { fixture.temp.cleanUp() }
        _ = try fixture.filled(6)
        try Data("\n".utf8).write(to: try segment(2))
        // At least seq 5 was there. Whether a sixth was, nothing says any more.
        #expect(read()?.gaps == [5...5])
        #expect(read()?.records.map(\.seq) == [1, 2, 3, 4])
        try Data([0xEF, 0xBB, 0xBF, 0x7B, 0x7D, 0x0A]).write(to: try segment(0))
        #expect(read() == TransportReplay(records: [], gaps: [1...5], exit: nil))
    }

    @Test func recordsOutOfOrderOrOverTheLineLimitAreCorrupt() throws {
        defer { fixture.temp.cleanUp() }
        _ = try fixture.filled(4)
        let first = try segment(0)
        let lines = try Data(contentsOf: first).split(separator: 0x0A)
        try (lines[1] + Data("\n".utf8) + lines[0] + Data("\n".utf8)).write(to: first)
        #expect(read()?.records.map(\.seq) == [2])
        #expect(read()?.gaps == [1...1, 3...4])
        try (lines[0] + Data("\n".utf8) + lines[1] + Data("\n".utf8)).write(to: first)
        #expect(read(.init(maxLineBytes: 39))?.records.isEmpty == true)
        #expect(read(.init(maxLineBytes: 40))?.records.count == 4)
    }

    @Test func aSequenceNumberBeyondAnyJournalIsCorrupt() throws {
        defer { fixture.temp.cleanUp() }
        _ = try fixture.filled(2)
        let wild = JournalRecord(seq: JournalFileName.maxSeq + 1, direction: .agentToHost, at: JournalFixture.now, id: nil, line: Data())
        let line = try BrokerLine.encode(JournalEntry.record(wild), maxBytes: .max)
        let handle = try FileHandle(forWritingTo: try segment(0))
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
        try handle.close()
        #expect(read()?.gaps == [3...3])
        #expect(read()?.records.map(\.seq) == [1, 2])
    }

    @Test func theReaderReportsHowTheAgentEnded() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(3)
        try journal.finish(JournalFixture.crashed)
        let replay = try #require(read())
        #expect(replay.exit == JournalFixture.crashed)
        #expect(replay.records.map(\.seq) == [1, 2, 3])
        #expect(replay.gaps.isEmpty)
    }

    @Test func theExitIsKnownEvenWhenRecordsBeforeItAreLost() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(6)
        try journal.finish(JournalFixture.crashed)
        try Data("junk\n".utf8).write(to: try segment(1))
        let replay = try #require(read())
        #expect(replay.records.map(\.seq) == [1, 2])
        #expect(replay.gaps == [3...6])
        #expect(replay.exit == JournalFixture.crashed)
    }

    @Test func nothingAfterTheExitIsRead() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(1)
        try journal.finish(JournalFixture.crashed)
        let late = JournalRecord(seq: 3, direction: .agentToHost, at: JournalFixture.now, id: nil, line: Data())
        let handle = try FileHandle(forWritingTo: try segment(0))
        try handle.seekToEnd()
        try handle.write(contentsOf: try BrokerLine.encode(JournalEntry.record(late), maxBytes: .max))
        try handle.close()
        #expect(read() == TransportReplay(records: try journal.records(after: nil).records, gaps: [], exit: JournalFixture.crashed))
    }

    @Test func aFolderThatIsNotAPrivateJournalReadsAsNothing() throws {
        defer { fixture.temp.cleanUp() }
        #expect(read() == nil)                                   // no folder
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        #expect(read() == nil)                                   // no journal in it
        try Data("{}".utf8).write(to: fixture.file("meta.json"))
        #expect(read() == nil)
        _ = try fixture.filled(2)
        #expect(read()?.records.count == 2)
        chmod(fixture.directory.path, 0o755)
        #expect(read() == nil)                                   // others can reach it
        chmod(fixture.directory.path, 0o000)
        #expect(read() == nil)                                   // it cannot be listed
        chmod(fixture.directory.path, 0o700)
    }

    @Test func aSegmentReplacedByALinkEndsTheReplay() throws {
        defer { fixture.temp.cleanUp() }
        _ = try fixture.filled(6)
        let outside = fixture.temp.file("outside.jsonl")
        let second = try segment(1)
        try FileManager.default.moveItem(at: second, to: outside)
        try FileManager.default.createSymbolicLink(at: second, withDestinationURL: outside)
        let replay = try #require(read())
        #expect(replay.records.map(\.seq) == [1, 2])
        #expect(replay.gaps == [3...6])
    }

    @Test func aDamagedPinnedCopyOnlyLosesItsOwnRecords() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(6)
        journal.pin(through: 4)
        let pinned = fixture.file(try fixture.names(.pinned)[0])
        let lines = try Data(contentsOf: pinned).split(separator: 0x0A)
        try (lines[0] + Data("\nnot a record\n".utf8) + lines[2] + Data("\n".utf8)).write(to: pinned)
        #expect(read()?.records.map(\.seq) == Array(1...6))        // the segments still hold them
        #expect(try journal.records(after: nil).records.count == 6)
        #expect(journal.checkpoint(through: 6) == [5...6])
        #expect(read()?.records.map(\.seq) == [1])
        #expect(read()?.gaps == [2...6])
        try FileManager.default.removeItem(at: pinned)
        try FileManager.default.createSymbolicLink(at: pinned, withDestinationURL: fixture.temp.file("nowhere"))
        #expect(read() == TransportReplay(records: [], gaps: [1...6], exit: nil))
    }

    @Test func aCraftedJournalLargerThanItsLimitsIsNotReadWhole() throws {
        defer { fixture.temp.cleanUp() }
        _ = try fixture.filled(50)
        let names = try fixture.names().compactMap(JournalFileName.init)
        let scan = try JournalScan.read(
            directory: fixture.directory, names: names.reversed(), files: SystemJournalFiles(),
            limits: .init(), budget: 1_000, tolerant: true
        )
        #expect(scan.records.map(\.seq) == Array(1...9))       // the oldest come first; the tenth is cut in half
        // The last file's name still says that 48 records came before it.
        #expect(scan.replay(after: 0, through: scan.maxSeq).gaps == [10...48])
        // A live journal does not take a part for the whole: it refuses.
        #expect(throws: JournalFailure.damaged(seq: 9)) {
            try JournalScan.read(
                directory: fixture.directory, names: names, files: SystemJournalFiles(), limits: .init(), budget: 1_000, tolerant: false
            )
        }
        let none = try JournalScan.read(
            directory: fixture.directory, names: names, files: SystemJournalFiles(), limits: .init(), budget: -5, tolerant: true
        )
        #expect(none.records.isEmpty)
        let small = JournalLimits(segmentBytes: 256, essentialBytes: 200, ephemeralBytes: 100, maxLineBytes: 100)
        #expect(JournalScan.budget(small) == 2 * 556 + 2 * BrokerLine.maxBytes(lineBytes: 100))
    }

    @Test func journalFileNamesAreStrict() {
        let name = JournalFileName(stream: .essential, seq: 42)
        #expect(name.name == "journal-0000000000000000042.jsonl")
        #expect(JournalFileName(name.name) == name)
        #expect(JournalFileName("stream-0000000000000000001.jsonl")?.stream == .ephemeral)
        #expect(JournalFileName("pinned-0000000000000000007.jsonl")?.seq == 7)
        let refused = [
            "journal-42.jsonl", "journal-0000000000000000000.jsonl", "journal-000000000000000004x.jsonl",
            "journal-0000000000000000042.json", "other-0000000000000000042.jsonl", "journal0000000000000000042.jsonl",
            "journal-9999999999999999999.jsonl", "journal-9007199254740993000.jsonl", "journal--000000000000000042.jsonl",
            "journal-٠٠٠٠٠٠٠٠٠٠٠٠٠٠٠٠٠٤٢.jsonl", "", "meta.json",
        ]
        for bad in refused { #expect(JournalFileName(bad) == nil, "\(bad)") }
        #expect(name.issued == 41)
        #expect(JournalFileName(stream: .pinned, seq: 7).issued == 7)
    }

    @Test func sequenceRangesMergeClipAndFindGaps() {
        var runs: [ClosedRange<Int64>] = []
        for seq: Int64 in [1, 2, 3, 7, 8, 10] { SeqRanges.append(seq, to: &runs) }
        #expect(runs == [1...3, 7...8, 10...10])
        #expect(SeqRanges.count(runs) == 6)
        #expect(SeqRanges.merged([[4...6, 20...21], runs, [5...5]]) == [1...8, 10...10, 20...21])
        #expect(SeqRanges.merged([]).isEmpty)
        #expect(SeqRanges.clipped([1...3, 5...9, 12...12], above: 6) == [7...9, 12...12])
        #expect(SeqRanges.clipped([1...3], above: 0) == [1...3])
        #expect(SeqRanges.gaps(present: [2, 3, 6], from: 1, through: 8) == [1...1, 4...5, 7...8])
        #expect(SeqRanges.gaps(present: [1, 2, 3], from: 2, through: 3).isEmpty)
        #expect(SeqRanges.gaps(present: [], from: 4, through: 3).isEmpty)
    }
}

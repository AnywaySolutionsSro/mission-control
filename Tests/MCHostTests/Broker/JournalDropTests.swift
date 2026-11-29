import Darwin
import Foundation
import Testing
@testable import MCHost

/// The journal's mark for a line that was too long to keep, and its message on the wire.
@Suite struct JournalDropTests {
    let fixture: JournalFixture

    init() throws {
        fixture = try JournalFixture()
    }

    @Test func aDropHasANumberOfItsOwnAndIsNoGap() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.make()
        _ = try journal.append(.agentToHost, line: Data("a".utf8), id: nil)
        #expect(try journal.appendDrop(bytes: 9 << 20) == JournalDrop(seq: 2, bytes: 9 << 20))
        #expect(try journal.appendDrop(bytes: -5) == JournalDrop(seq: 3, bytes: 0))
        _ = try journal.append(.agentToHost, line: Data("b".utf8), id: nil)
        #expect(journal.lastSeq == 4)
        let all = try journal.records(after: nil)
        #expect(all.records.map(\.seq) == [1, 4])
        #expect(all.drops == [JournalDrop(seq: 2, bytes: 9 << 20), JournalDrop(seq: 3, bytes: 0)])
        #expect(all.gaps.isEmpty)
        #expect(try journal.records(after: 2).drops == [JournalDrop(seq: 3, bytes: 0)])

        // On disk it is one small line, and a journal opened later goes on after it.
        let text = String(decoding: try Data(contentsOf: fixture.file(try fixture.names(.essential)[0])), as: UTF8.self)
        #expect(text.contains(#"{"at":1796000000000,"dropped":9437184,"seq":2}"#))
        var reopened = try fixture.make()
        #expect(reopened.lastSeq == 4)
        #expect(try reopened.appendDrop(bytes: 1).seq == 5)
        let read = try #require(JournalReader.read(directory: fixture.directory, limits: .init()))
        #expect(read.drops.map(\.seq) == [2, 3, 5])
        #expect(read.gaps.isEmpty)
    }

    @Test func aDropIsRefusedLikeAnAgentLine() throws {
        defer { fixture.temp.cleanUp() }
        let first = JournalRecord(seq: 1, direction: .agentToHost, at: JournalFixture.now, id: nil, line: JournalFixture.line(150))
        var journal = try fixture.make(limits: JournalLimits(segmentBytes: 256, essentialBytes: try JournalFixture.cost(first) + 20))
        _ = try journal.append(.agentToHost, line: JournalFixture.line(150), id: nil)
        // At the cap: no room is made for it.
        #expect(throws: JournalFailure.full) { try journal.appendDrop(bytes: 9) }
        fixture.files.failAppends(with: ENOSPC)
        _ = journal.checkpoint(through: 1)
        #expect(throws: JournalFailure.io(errno: ENOSPC)) { try journal.appendDrop(bytes: 9) }
        fixture.files.failAppends(with: nil)
        #expect(try journal.appendDrop(bytes: 9).seq == 2)
        try journal.finish(JournalFixture.crashed)
        #expect(throws: JournalFailure.finished) { try journal.appendDrop(bytes: 9) }
    }

    @Test func theLastNumberIsKeptForTheExit() throws {
        defer { fixture.temp.cleanUp() }
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data().write(to: fixture.file(JournalFileName(stream: .essential, seq: JournalFileName.maxSeq - 1).name))
        var journal = try fixture.make()
        #expect(try journal.appendDrop(bytes: 1).seq == JournalFileName.maxSeq - 1)
        #expect(throws: JournalFailure.full) { try journal.appendDrop(bytes: 1) }
        try journal.finish(JournalFixture.crashed)
        #expect(journal.lastSeq == JournalFileName.maxSeq)
    }

    @Test func aPinnedHandshakeKeepsItsDrops() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.make(limits: JournalLimits(segmentBytes: 256))
        _ = try journal.append(.agentToHost, line: JournalFixture.line(40), id: nil)
        _ = try journal.appendDrop(bytes: 77)
        for _ in 0..<6 { _ = try journal.append(.agentToHost, line: JournalFixture.line(40), id: nil) }
        journal.pin(through: 2)
        _ = journal.checkpoint(through: 6)
        let kept = try journal.records(after: nil)
        #expect(kept.drops == [JournalDrop(seq: 2, bytes: 77)])
        #expect(kept.records.first?.seq == 1)
        #expect(kept.gaps.first?.lowerBound == 3)
        // A journal opened later finds the copy complete, with the drop in it.
        let reopened = try fixture.make(limits: JournalLimits(segmentBytes: 256))
        #expect(try reopened.records(after: nil).drops == [JournalDrop(seq: 2, bytes: 77)])
        #expect(try fixture.names(.pinned).count == 1)
    }

    @Test func aDropWithANegativeLengthIsACorruptLine() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.make()
        _ = try journal.append(.agentToHost, line: Data("a".utf8), id: nil)
        let file = fixture.file(try fixture.names(.essential)[0])
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"at":1796000000000,"dropped":-1,"seq":2}"#.utf8) + [0x0A])
        try handle.close()
        let read = try #require(JournalReader.read(directory: fixture.directory, limits: .init()))
        #expect(read.drops.isEmpty)
        #expect(read.records.map(\.seq) == [1])
        #expect(read.gaps == [2...2])
    }

    @Test func anEntryRoundTripsAndABuildThatDoesNotKnowItCannotMistakeItForARecord() throws {
        let entry = JournalEntry.dropped(JournalDrop(seq: 7, bytes: 12), at: JournalFixture.now)
        let line = try BrokerLine.encode(entry, maxBytes: .max)
        #expect(try BrokerLine.decode(JournalEntry.self, from: line, maxBytes: .max) == entry)
        #expect(entry.seq == 7)
        #expect(entry.lineBytes == 0)
        // It has no `dir` and no `line`: a reader without this kind fails to decode it as a
        // record and ends its replay there, in a gap. It never shows it as an agent's line.
        #expect(throws: (any Error).self) { try BrokerLine.decode(JournalRecord.self, from: line, maxBytes: .max) }
    }

    @Test func theWireCarriesADropAndRefusesNumbersThatAreNotOne() throws {
        let message = BrokerToHost.dropped(JournalDrop(seq: 7, bytes: 9 << 20))
        let line = try BrokerLine.encode(message, maxBytes: .max)
        #expect(String(decoding: line, as: UTF8.self) == #"{"dropped":{"bytes":9437184,"seq":7}}"# + "\n")
        #expect(try BrokerLine.decode(BrokerToHost.self, from: line, maxBytes: .max) == message)
        for bad in [#"{"dropped":{"bytes":-1,"seq":7}}"#, #"{"dropped":{"bytes":1,"seq":0}}"#, #"{"dropped":{"seq":7}}"#, #"{"dropped":{"bytes":1}}"#] {
            #expect(throws: BrokerLineError.malformed) { try BrokerLine.decode(BrokerToHost.self, from: Data(bad.utf8), maxBytes: .max) }
        }
        // A host of a later build may send a kind this one does not know: it is `unknown`, and skipped.
        #expect(try BrokerLine.decode(HostToBroker.self, from: Data(#"{"dropped":{"bytes":1,"seq":7}}"#.utf8), maxBytes: .max) == .unknown)
        #expect(try BrokerLine.decode(BrokerToHost.self, from: Data(#"{"droppedTwice":{"seq":7}}"#.utf8), maxBytes: .max) == .unknown)
        let replay = TransportReplay(records: [], gaps: [], exit: nil)
        #expect(replay.drops.isEmpty)
    }

    @Test func anExitSaysHowManyLinesWereLostAndOnlyThen() throws {
        defer { fixture.temp.cleanUp() }
        let plain = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")
        #expect(plain.lost == 0)
        let text = String(decoding: try BrokerLine.encode(plain, maxBytes: .max), as: UTF8.self)
        #expect(!text.contains("lost"))
        #expect(try BrokerLine.decode(AgentExit.self, from: Data(text.utf8), maxBytes: .max) == plain)

        let short = AgentExit(status: nil, signal: SIGTERM, reason: .requested, stderrTail: "tail", lost: 3)
        let line = try BrokerLine.encode(BrokerToHost.exited(short, seq: 9), maxBytes: .max)
        #expect(String(decoding: line, as: UTF8.self).contains(#""lost":3"#))
        #expect(try BrokerLine.decode(BrokerToHost.self, from: line, maxBytes: .max) == .exited(short, seq: 9))
        // A count below zero means nothing: it is none.
        #expect(AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "", lost: -4).lost == 0)
        let negative = Data(#"{"lost":-4,"reason":"endOfStream","status":0,"stderrTail":""}"#.utf8)
        #expect(try BrokerLine.decode(AgentExit.self, from: negative, maxBytes: .max).lost == 0)

        // The journal keeps the count with the exit.
        var journal = try fixture.make()
        try journal.finish(short)
        #expect(journal.exit?.lost == 3)
        #expect(JournalReader.read(directory: fixture.directory, limits: .init())?.exit == short)
    }
}

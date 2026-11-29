import Darwin
import Foundation
import Testing
@testable import MCHost

@Suite struct JournalCompactionTests {
    static let streamPrefix = Data(#"{"type":"stream_event""#.utf8)
    static let assistantMessage = Data(#"{"type":"assistant","message":{"content":"done"}}"#.utf8)

    let fixture: JournalFixture

    init() throws { fixture = try JournalFixture() }

    static func streamEvent(_ bytes: Int) -> Data {
        streamPrefix + Data(repeating: UInt8(ascii: "d"), count: bytes - streamPrefix.count)
    }

    @Test func checkpointDropsWholeSegmentsButNeverThePinnedHandshake() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled()
        let before = try journal.records(after: nil).records
        journal.pin(through: 4)                                    // seq 1...4: the handshake
        let dropped = journal.checkpoint(through: 40)
        let kept = try journal.records(after: nil)
        #expect(kept.records.prefix(4).map(\.seq) == [1, 2, 3, 4])
        #expect(Array(kept.records.prefix(4)) == Array(before.prefix(4)))
        #expect(kept.gaps == dropped)
        #expect(dropped == [5...40])
        #expect(!kept.records.contains { (5...36).contains($0.seq) })   // whole segments only
        #expect(kept.records.last?.seq == 50)
        #expect(kept.records.count == 14)
        #expect(journal.firstSeq == 1)
        #expect(try fixture.names(.essential).count == 5)
        #expect(try fixture.names(.pinned) == ["pinned-0000000000000000004.jsonl"])
        #expect(try journal.records(after: 30).gaps == [31...40])
        // The same after the broker's journal is opened again.
        let reopened = try fixture.make()
        #expect(try reopened.records(after: nil).gaps == [5...40])
        #expect(reopened.essentialBytes == journal.essentialBytes)
    }

    @Test func aCheckpointInsideASegmentKeepsThatSegment() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(6)
        #expect(journal.checkpoint(through: 3) == [1...2])
        #expect(try journal.records(after: nil).records.map(\.seq) == [3, 4, 5, 6])
        #expect(journal.firstSeq == 3)
        #expect(journal.checkpoint(through: 3).isEmpty)
        #expect(journal.checkpoint(through: 0).isEmpty)
    }

    @Test func aCheckpointOfEverythingLeavesAJournalThatGoesOn() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(5)
        let bytes = journal.essentialBytes
        #expect(journal.checkpoint(through: 99) == [1...5])
        #expect(journal.essentialBytes == 0)
        #expect(bytes > 0)
        #expect(journal.firstSeq == 6)
        // One empty file is left: its name says which number comes next.
        #expect(try fixture.names() == ["journal-0000000000000000006.jsonl"])
        #expect(JournalReader.read(directory: fixture.directory, limits: .init()) == TransportReplay(records: [], gaps: [1...5], exit: nil))
        var reopened = try fixture.make()
        #expect(reopened.lastSeq == 5)
        #expect(reopened.firstSeq == 6)
        #expect(try reopened.append(.agentToHost, line: JournalFixture.line(40), id: nil).seq == 6)
        let all = try reopened.records(after: nil)
        #expect(all.records.map(\.seq) == [6])
        #expect(all.gaps == [1...5])
        #expect(reopened.checkpoint(through: 6) == [6...6])
        #expect(reopened.checkpoint(through: 6).isEmpty)
        #expect(try fixture.names() == ["journal-0000000000000000007.jsonl"])
    }

    @Test func aSegmentThatCannotBeRemovedIsKept() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(6)
        fixture.files.failRemoves(with: EPERM)
        #expect(journal.checkpoint(through: 6).isEmpty)
        #expect(try journal.records(after: nil).records.count == 6)
        fixture.files.failRemoves(with: nil)
        #expect(journal.checkpoint(through: 6) == [1...6])
    }

    @Test func theLastNumberIsNeverDroppedWithItsSegment() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(6)
        // A full disk: the empty file that would keep the number cannot be made.
        fixture.files.failCreates(with: ENOSPC)
        #expect(journal.checkpoint(through: 6) == [1...4])
        #expect(try fixture.names() == ["journal-0000000000000000005.jsonl"])
        #expect(try fixture.make().lastSeq == 6)
        fixture.files.failCreates(with: nil)
        #expect(journal.checkpoint(through: 6) == [5...6])
        #expect(try fixture.make().lastSeq == 6)
    }

    @Test func aWiderPinThatCouldNotBeCopiedProtectsItsRecords() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(8)
        journal.pin(through: 2)
        fixture.files.failAppends(with: ENOSPC)
        journal.pin(through: 5)
        #expect(journal.checkpoint(through: 8) == [7...8])       // seq 3...6 stay with the segments of 3...5
        #expect(try journal.records(after: nil).records.map(\.seq) == [1, 2, 3, 4, 5, 6])
        fixture.files.failAppends(with: nil)
        #expect(journal.checkpoint(through: 8) == [6...6])
        #expect(try journal.records(after: nil).records.map(\.seq) == [1, 2, 3, 4, 5])
        #expect(try fixture.names(.pinned) == ["pinned-0000000000000000005.jsonl"])
    }

    @Test func aFinishedJournalIsNotCompacted() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(4)
        try journal.finish(JournalFixture.crashed)
        #expect(journal.checkpoint(through: 5).isEmpty)
        #expect(JournalReader.read(directory: fixture.directory, limits: .init())?.exit == JournalFixture.crashed)
    }

    @Test func thePinOnlyGrowsAndNeverPassesTheLastRecord() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(8)
        journal.pin(through: 3)
        journal.pin(through: 2)
        journal.pin(through: 0)
        #expect(try fixture.names(.pinned) == ["pinned-0000000000000000003.jsonl"])
        #expect(journal.checkpoint(through: 4) == [4...4])
        journal.pin(through: 99)
        #expect(try fixture.names(.pinned) == ["pinned-0000000000000000008.jsonl"])
        #expect(journal.checkpoint(through: 8).isEmpty)       // everything left is pinned
        let all = try journal.records(after: nil)
        #expect(all.records.map(\.seq) == [1, 2, 3, 5, 6, 7, 8])
        #expect(all.gaps == [4...4])
        #expect(try fixture.names(.essential) == ["journal-0000000000000000009.jsonl"])
    }

    @Test func aPinThatCouldNotBeCopiedStillProtectsTheHandshake() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(8)
        fixture.files.failAppends(with: ENOSPC)
        fixture.files.tearAppends(after: 30)
        journal.pin(through: 3)
        // No copy yet: the segments holding seq 1...3 stay (and seq 4 with them).
        #expect(journal.checkpoint(through: 8) == [5...8])
        #expect(try journal.records(after: nil).records.map(\.seq) == [1, 2, 3, 4])
        fixture.files.failAppends(with: nil)
        #expect(journal.checkpoint(through: 8) == [4...4])
        let all = try journal.records(after: nil)
        #expect(all.records.map(\.seq) == [1, 2, 3])
        #expect(all.gaps == [4...8])
    }

    @Test func aPinWaitsWhileTheJournalCannotBeReadOrCreated() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(4)
        fixture.files.failReads(with: EIO)
        journal.pin(through: 2)
        fixture.files.failReads(with: nil)
        fixture.files.failCreates(with: ENOSPC)
        // Neither the copy nor the file that keeps the last number can be made: nothing is dropped.
        #expect(journal.checkpoint(through: 4).isEmpty)
        #expect(journal.checkpoint(through: 3) == [])
        #expect(try fixture.names(.pinned).isEmpty)
        #expect(try fixture.names(.essential).count == 2)
        fixture.files.failCreates(with: nil)
        #expect(journal.checkpoint(through: 4) == [3...4])
        #expect(try fixture.names(.pinned).count == 1)
        #expect(try fixture.names(.essential) == ["journal-0000000000000000005.jsonl"])
        #expect(try journal.records(after: nil).records.map(\.seq) == [1, 2])
    }

    @Test func aPinTornByACrashIsFinishedAfterReopening() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(6)
        journal.pin(through: 4)
        // A crash while the copy was written: it holds one record and half of the next.
        let pinned = fixture.file(try fixture.names(.pinned)[0])
        let content = try Data(contentsOf: pinned)
        let firstLine = try #require(content.firstIndex(of: 0x0A))
        try content.prefix(firstLine + 10).write(to: pinned)
        var reopened = try fixture.make()
        #expect(reopened.lastSeq == 6)
        #expect(reopened.checkpoint(through: 6) == [5...6])
        #expect(try Data(contentsOf: pinned) == content)
        #expect(try reopened.records(after: nil).records.map(\.seq) == [1, 2, 3, 4])
    }

    @Test func aCompletePinSurvivesReopeningUntouched() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(6)
        journal.pin(through: 2)
        #expect(journal.checkpoint(through: 6) == [3...6])
        var reopened = try fixture.make()
        // Nothing else holds the handshake now: the copy must not be rewritten in place.
        fixture.files.failCreates(with: ENOSPC)
        fixture.files.failAppends(with: ENOSPC)
        #expect(reopened.checkpoint(through: 6).isEmpty)
        #expect(try reopened.records(after: nil).records.map(\.seq) == [1, 2])
        #expect(reopened.firstSeq == 1)
        fixture.files.failCreates(with: nil)
        fixture.files.failAppends(with: nil)
        #expect(try reopened.append(.agentToHost, line: Data(), id: nil).seq == 7)
    }

    @Test func aWiderPinReplacesTheOlderCopy() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(6)
        journal.pin(through: 2)
        #expect(journal.checkpoint(through: 2) == [])
        fixture.files.failRemoves(with: EPERM)
        journal.pin(through: 4)
        fixture.files.failRemoves(with: nil)
        // The older copy could not be removed: it is read again, and each record still comes once.
        #expect(try fixture.names(.pinned).count == 2)
        #expect(try journal.records(after: nil).records.map(\.seq) == [1, 2, 3, 4, 5, 6])
        // The next checkpoint removes it.
        #expect(journal.checkpoint(through: 0).isEmpty)
        #expect(try fixture.names(.pinned) == ["pinned-0000000000000000004.jsonl"])
        #expect(try journal.records(after: nil).records.map(\.seq) == [1, 2, 3, 4, 5, 6])
    }

    @Test func leftoversOfAnEarlierOwnerAreRemovedOnOpening() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.filled(6)
        journal.pin(through: 2)
        fixture.files.failRemoves(with: EPERM)
        journal.pin(through: 4)                                  // leaves the older copy behind
        fixture.files.failRemoves(with: nil)
        let stale = ["journal-0000000000000000004.jsonl", "stream-0000000000000000002.jsonl", "pinned-0000000000000000003.jsonl"]
        for name in stale { try Data().write(to: fixture.file(name)) }
        try Data("{\"half".utf8).write(to: fixture.file("journal-0000000000000000006.jsonl"))
        try Data().write(to: fixture.file("journal-0000000000000000007.jsonl"))       // says: six are used
        let reopened = try fixture.make()
        #expect(try fixture.names() == [
            "journal-0000000000000000001.jsonl", "journal-0000000000000000003.jsonl", "journal-0000000000000000005.jsonl",
            "journal-0000000000000000007.jsonl", "pinned-0000000000000000004.jsonl",
        ])
        #expect(reopened.lastSeq == 6)
        #expect(try reopened.records(after: nil).records.map(\.seq) == [1, 2, 3, 4, 5, 6])
    }

    @Test func aMarkNothingNeedsAnyMoreIsRemoved() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.make(ephemeralPrefixes: [Self.streamPrefix])
        _ = try journal.append(.agentToHost, line: Self.assistantMessage, id: nil)
        #expect(journal.checkpoint(through: 1) == [1...1])
        #expect(try fixture.names() == ["journal-0000000000000000002.jsonl"])
        // The next record goes to the other stream, so the mark stays empty and says nothing new.
        _ = try journal.append(.agentToHost, line: Self.streamEvent(60), id: nil)
        fixture.files.failRemoves(with: EPERM)
        #expect(journal.checkpoint(through: 0).isEmpty)
        #expect(try fixture.names().count == 2)
        fixture.files.failRemoves(with: nil)
        #expect(journal.checkpoint(through: 0).isEmpty)
        #expect(try fixture.names() == ["stream-0000000000000000002.jsonl"])
        #expect(try journal.append(.agentToHost, line: Self.assistantMessage, id: nil).seq == 3)
        #expect(try fixture.make().lastSeq == 3)
    }

    @Test func aFileWhoseOnlyWriteFailedIsRemovedOnceItSaysNothing() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.make(ephemeralPrefixes: [Self.streamPrefix])
        fixture.files.failAppends(with: ENOSPC)
        fixture.files.tearAppends(after: 10)
        #expect(throws: JournalFailure.io(errno: ENOSPC)) { try journal.append(.agentToHost, line: Self.assistantMessage, id: nil) }
        fixture.files.failAppends(with: nil)
        #expect(journal.checkpoint(through: 0).isEmpty)          // still the proof that no number is used
        #expect(try fixture.names() == ["journal-0000000000000000001.jsonl"])
        _ = try journal.append(.agentToHost, line: Self.streamEvent(60), id: nil)
        #expect(journal.checkpoint(through: 0).isEmpty)
        #expect(try fixture.names() == ["stream-0000000000000000001.jsonl"])
        #expect(try journal.records(after: nil).records.map(\.seq) == [1])
    }

    @Test func ephemeralRecordsAreDroppedFirstAndLeaveAGap() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.make(limits: .init(ephemeralBytes: 1_024), ephemeralPrefixes: [Self.streamPrefix])
        for _ in 0..<100 { _ = try journal.append(.agentToHost, line: Self.streamEvent(100), id: nil) }
        let last = try journal.append(.agentToHost, line: Self.assistantMessage, id: nil)
        let all = try journal.records(after: nil)
        #expect(all.records.last?.line == Self.assistantMessage)
        #expect(!all.gaps.isEmpty)
        #expect(all.gaps.first?.lowerBound == 1)
        #expect(all.records.count < 10)
        #expect(all.records.count > 1)
        #expect(journal.essentialBytes == (try JournalFixture.cost(last)))
        #expect(journal.ephemeralBytes <= 1_024 + (try JournalFixture.cost(all.records[0])))
        #expect(try fixture.names(.essential).count == 1)
        // The gaps and the records together are every sequence number, once.
        let covered = all.gaps.flatMap { Array($0) } + all.records.map(\.seq)
        #expect(covered.sorted() == Array(1...101))
        let reopened = try fixture.make(limits: .init(ephemeralBytes: 1_024), ephemeralPrefixes: [Self.streamPrefix])
        #expect(try reopened.records(after: nil).gaps == all.gaps)
        #expect(reopened.ephemeralBytes == journal.ephemeralBytes)
    }

    @Test func onlyAgentLinesWithAGivenPrefixAreEphemeral() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.make(ephemeralPrefixes: [Data(), Self.streamPrefix])
        _ = try journal.append(.agentToHost, line: Self.assistantMessage, id: nil)
        _ = try journal.append(.hostToAgent, line: Self.streamEvent(60), id: nil)
        _ = try journal.append(.agentToHost, line: Self.streamEvent(60), id: UUID())
        #expect(journal.ephemeralBytes == 0)
        _ = try journal.append(.agentToHost, line: Self.streamEvent(60), id: nil)
        #expect(journal.ephemeralBytes > 0)
        #expect(try fixture.names(.ephemeral) == ["stream-0000000000000000004.jsonl"])
    }

    @Test func aCheckpointDropsEphemeralSegmentsToo() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.make(ephemeralPrefixes: [Self.streamPrefix])
        _ = try journal.append(.agentToHost, line: Self.streamEvent(60), id: nil)
        _ = try journal.append(.agentToHost, line: Self.assistantMessage, id: nil)
        _ = try journal.append(.agentToHost, line: Self.streamEvent(60), id: nil)
        #expect(journal.checkpoint(through: 2) == [2...2])   // the ephemeral segment also holds seq 3
        #expect(journal.checkpoint(through: 3) == [1...1, 3...3])
        #expect(journal.ephemeralBytes == 0)
        _ = try journal.append(.agentToHost, line: Self.streamEvent(60), id: nil)
        #expect(try journal.records(after: nil).records.map(\.seq) == [4])
    }

    @Test func aRingThatCannotBeTrimmedKeepsItsRecords() throws {
        defer { fixture.temp.cleanUp() }
        var journal = try fixture.make(limits: .init(ephemeralBytes: 400), ephemeralPrefixes: [Self.streamPrefix])
        fixture.files.failRemoves(with: EPERM)
        for _ in 0..<6 { _ = try journal.append(.agentToHost, line: Self.streamEvent(100), id: nil) }
        #expect(try journal.records(after: nil).records.count == 6)
        fixture.files.failRemoves(with: nil)
        _ = try journal.append(.agentToHost, line: Self.streamEvent(100), id: nil)
        #expect(journal.ephemeralBytes <= 400 + 300)
        #expect(try journal.records(after: nil).gaps.first?.lowerBound == 1)
    }
}

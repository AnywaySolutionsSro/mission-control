import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// N2 review, Minor 3: on a link slower than what is sent, non-urgent lines are admitted by
/// time and long lines go in pieces sized to the link, so an approval waits behind a fraction
/// of a second of it, not behind 16 KiB.
@Suite struct SlowLinkFlowTests {
    let start = ContinuousClock.now

    /// A window that has measured `rate` bytes per second with lines waiting.
    func window(rate: Double) -> FlowWindow {
        var window = FlowWindow(acknowledged: 0, at: start)
        window.acknowledged(Int64(rate / 5), at: start + .milliseconds(200), held: true)
        return window
    }

    @Test func onlyALinkLimitedSampleSetsTheRate() {
        var window = FlowWindow(acknowledged: 0, at: start)
        // Little to send on a fast link: no rate, not at the floor.
        window.acknowledged(400, at: start + .milliseconds(200))
        #expect(window.rate == nil)
        #expect(!window.isAtFloor)
        #expect(window.pieceBytes == LineParts.splitAbove)
        // A burst that just left is no queue: it was not there when the sample started.
        window.acknowledged(800, at: start + .milliseconds(400), onTheWay: 20_000)
        #expect(window.rate == nil)
        // A queue that stood all through the sample is.
        window.acknowledged(1_200, at: start + .milliseconds(600), onTheWay: 20_000)
        #expect(window.rate == 2_000)
        #expect(window.isAtFloor)
    }

    @Test func atTheFloorAdmissionAndPiecesFollowTheLink() {
        let slow = window(rate: 2_000)
        #expect(slow.isAtFloor)
        #expect(slow.admissionBytes == 800)
        #expect(slow.pieceBytes == FlowWindow.minimumPieceBytes)
        let slower = window(rate: 500)
        #expect(slower.admissionBytes == FlowWindow.minimumAdmissionBytes)
        let medium = window(rate: 25_000)
        #expect(medium.isAtFloor)
        #expect(medium.pieceBytes == 5_000)
        #expect(medium.admissionBytes == 10_000)
        // The spec's degraded link (about 100 KB/s) is not at the floor.
        let degraded = window(rate: 100_000)
        #expect(!degraded.isAtFloor)
        #expect(degraded.pieceBytes == LineParts.splitAbove)
    }

    /// A scheduler at the floor of a 2 KB/s link.
    func slowScheduler(cuts: Bool) -> OutboundScheduler {
        var scheduler = OutboundScheduler()
        scheduler.cutsLongLines = cuts
        scheduler.acknowledge(0, at: start)
        scheduler.enqueue(Data(repeating: 1, count: 2_000), in: .normal)
        _ = scheduler.next()
        scheduler.acknowledge(400, at: start + .milliseconds(200))
        scheduler.acknowledge(800, at: start + .milliseconds(400))
        scheduler.acknowledge(1_200, at: start + .milliseconds(600))
        #expect(scheduler.window?.isAtFloor == true)
        return scheduler
    }

    @Test func atTheFloorANonUrgentLineWaitsForTimeNotBytes() {
        var scheduler = slowScheduler(cuts: false)
        // 800 bytes are on the way: a 600-byte line would make 1 400, past 800.
        scheduler.enqueue(Data(repeating: 2, count: 600), in: .push)
        #expect(scheduler.next() == nil)
        // Urgent lines keep their reserve.
        scheduler.enqueue(Data(repeating: 3, count: 600), in: .urgent)
        #expect(scheduler.next()?.count == 600)
        // Once less than the smallest step is on the way, any line starts.
        scheduler.acknowledge(Int64(scheduler.written) - 100, at: start + .milliseconds(800))
        #expect(scheduler.next()?.count == 600)
    }

    @Test func aLongLineIsCutWhenItIsNextIntoPiecesOfTheLink() throws {
        var scheduler = slowScheduler(cuts: true)
        scheduler.acknowledge(Int64(scheduler.written), at: start + .milliseconds(800))
        let message = ServerMessage.error(String(repeating: "é", count: 3_000))
        let line = try LineCodec.encode(message)
        scheduler.enqueue(squashing: message, line: line, in: .push, encode: ControlServer.encode)
        // The event stream is never cut.
        scheduler.enqueue(DegradedLink.line(1, bytes: 40_000), in: .urgent)
        #expect(scheduler.next()?.count == 40_000)
        scheduler.acknowledge(Int64(scheduler.written), at: start + .milliseconds(900))
        let next = scheduler.next()
        let first = try #require(next)
        #expect(first.count <= scheduler.window!.pieceBytes)
        // Still one entry in its lane, and opaque to squashing.
        #expect(scheduler.count(in: .push) == 1)
        var pieces = [first]
        while let piece = scheduler.next() {
            pieces.append(piece)
            scheduler.acknowledge(Int64(scheduler.written), at: start + .seconds(1))
        }
        #expect(pieces.count > 5)
        #expect(pieces.allSatisfy { $0.count <= FlowWindow.minimumPieceBytes })
        #expect(scheduler.count(in: .push) == 0)
        var assembler = LineAssembler()
        var joined: Data?
        for piece in pieces {
            guard case .linePart(let id, let index, let last, let text) = try LineCodec.decode(ServerMessage.self, from: piece)
            else { Issue.record("not a piece"); return }
            joined = try assembler.take(id: id, index: index, last: last, text: text)
        }
        #expect(try LineCodec.decode(ServerMessage.self, from: try #require(joined)) == message)
    }

    @Test func aLineInPiecesIsABarrierToSquashing() throws {
        var scheduler = slowScheduler(cuts: true)
        scheduler.acknowledge(Int64(scheduler.written), at: start + .milliseconds(800))
        let rewrite = ServerMessage.timeline(
            sessionId: "s", items: [TimelineItem(id: "m", at: Date(timeIntervalSince1970: 0), kind: .assistantText(text: String(repeating: "a", count: 2_000)))],
            reset: false)
        scheduler.enqueue(squashing: rewrite, line: try LineCodec.encode(rewrite), in: .push, encode: ControlServer.encode)
        let started = scheduler.next()
        #expect(started != nil)
        let append = ServerMessage.timelineAppend(sessionId: "s", itemId: "m", offset: 2_000, text: "b")
        scheduler.enqueue(squashing: append, line: try LineCodec.encode(append), in: .push, encode: ControlServer.encode)
        #expect(scheduler.count(in: .push) == 2)
    }
}

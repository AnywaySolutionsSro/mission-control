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
        #expect(slow.admissionBytes == 800 + FlowWindow.minimumPieceBytes)
        #expect(slow.pieceBytes == FlowWindow.minimumPieceBytes)
        let slower = window(rate: 500)
        #expect(slower.admissionBytes == 200 + FlowWindow.minimumPieceBytes)
        let medium = window(rate: 25_000)
        #expect(medium.isAtFloor)
        #expect(medium.pieceBytes == 5_000)
        #expect(medium.admissionBytes == 15_000)
        // The spec's degraded link (about 100 KB/s) is not at the floor.
        let degraded = window(rate: 100_000)
        #expect(!degraded.isAtFloor)
        #expect(degraded.pieceBytes == LineParts.splitAbove)
    }

    /// A scheduler at the floor of a 2 KB/s link.
    func slowScheduler(cuts: Bool) -> OutboundScheduler {
        var scheduler = OutboundScheduler()
        scheduler.cutsLongLines = cuts
        scheduler.adaptsToSlowLinks = true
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
        // 800 bytes are on the way: a 600-byte line would make 1 400, past 1 312.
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

    /// 600-byte lines every 200 ms (3 KB/s) into the push lane of a 16 kbit/s link for 60 s:
    /// how many arrived, and whether the lane ever filled (the client would be cut off).
    func feed(clientAdapts: Bool, hostAdapts: Bool) -> (delivered: Int, filled: Bool) {
        var link = DegradedLink(rtt: .milliseconds(150), loss: 0.01, kbps: 16)
        link.textCompression = 1
        link.clientAdapts = clientAdapts
        var run = link.run()
        run.scheduler.adaptsToSlowLinks = hostAdapts
        var (next, filled, due) = (0, false, Duration.zero)
        while run.elapsed < .seconds(60) {
            if run.elapsed >= due {
                if run.scheduler.hasRoom(in: .push) {
                    run.scheduler.enqueue(DegradedLink.line(next, bytes: 600), in: .push)
                    next += 1
                } else {
                    filled = true
                }
                due += .milliseconds(200)
            }
            run.step()
        }
        return (run.delivered, filled)
    }

    /// Re-review: an L1-era client (no `ClientFeature.adaptiveAck`) acknowledges every 8 KiB or
    /// every 2 s. The host keeps the window's rule for it, so it gets the whole link (2 KB/s
    /// is about 200 such lines a minute) and is never cut off. Admitting it by time, as for a
    /// client that adapts, would leave it a fraction of that.
    @Test func anOlderClientIsNotStarvedAtTheFloor() {
        let older = feed(clientAdapts: false, hostAdapts: false)
        #expect(older.delivered >= 190, "\(older.delivered)")
        #expect(!older.filled)
        let starved = feed(clientAdapts: false, hostAdapts: true)
        #expect(starved.delivered < older.delivered / 2, "\(starved.delivered)")
        // A current client gets the whole link too: it acknowledges the bytes of a line
        // still arriving, and is not sent a pong for each acknowledgement.
        let current = feed(clientAdapts: true, hostAdapts: true)
        #expect(!current.filled)
        #expect(current.delivered >= older.delivered, "\(current.delivered)")
    }

    @Test func linesAreCutAtEightKilobytesUntilTheLinkIsMeasured() throws {
        var scheduler = OutboundScheduler()
        scheduler.cutsLongLines = true
        scheduler.adaptsToSlowLinks = true
        #expect(scheduler.pieceLimit == LineParts.unmeasuredPieceBytes)
        scheduler.acknowledge(0, at: start)
        #expect(scheduler.pieceLimit == LineParts.unmeasuredPieceBytes)
        let line = try LineCodec.encode(ServerMessage.error(String(repeating: "x", count: 20_000)))
        scheduler.enqueue(line, in: .normal)
        let first = scheduler.next()
        #expect((first?.count ?? .max) <= LineParts.unmeasuredPieceBytes)
        // Measured fast (lines waited, 1 MB/s): 32 KiB.
        scheduler.acknowledge(200_000, at: start + .milliseconds(200))
        var fast = OutboundScheduler()
        fast.adaptsToSlowLinks = true
        fast.acknowledge(0, at: start)
        for index in 0..<40 { fast.enqueue(DegradedLink.line(index, bytes: 1_000), in: .normal) }
        while fast.next() != nil {}
        fast.acknowledge(Int64(fast.written), at: start + .milliseconds(200))
        #expect(fast.window?.rate != nil)
        #expect(fast.pieceLimit == LineParts.splitAbove)
        // A client that does not adapt gets 32 KiB pieces even at the floor.
        var older = slowScheduler(cuts: true)
        older.adaptsToSlowLinks = false
        #expect(older.pieceLimit == LineParts.splitAbove)
        #expect(slowScheduler(cuts: true).pieceLimit == FlowWindow.minimumPieceBytes)
    }

    @Test func aSampleTheHostItselfHeldBackNeverLowersTheRate() {
        var window = window(rate: 2_000)
        // Lines waited, but only for the host's own admission (no standing queue): a lower
        // sample is not the link.
        window.acknowledged(400 + 200, at: start + .milliseconds(400), held: true, onTheWay: 300)
        #expect(window.rate == 2_000)
        // A higher one raises it.
        window.acknowledged(600 + 600, at: start + .milliseconds(600), held: true, onTheWay: 300)
        #expect(window.rate == 3_000)
        // A queue that stood all through two samples lowers it: the link is slower.
        window.acknowledged(1_200 + 100, at: start + .milliseconds(800), held: true, onTheWay: 5_000)
        window.acknowledged(1_300 + 100, at: start + .milliseconds(1_000), held: true, onTheWay: 5_000)
        #expect(window.rate == 3_000)
        for index in 0..<FlowWindow.samplesKept {
            window.acknowledged(1_400 + 100 * Int64(index + 1), at: start + .milliseconds(1_200 + 200 * index), held: true, onTheWay: 5_000)
        }
        #expect(window.rate == 500)
    }

    @Test func aBusyAdaptingClientIsNotSentAPongForEveryAcknowledgement() {
        var scheduler = slowScheduler(cuts: false)
        let now = start + .seconds(1)
        var answers: [Bool] = []
        answers.append(scheduler.answersPing(acknowledging: true, at: now))
        // 800 bytes on the way: within two seconds, no pong for an acknowledgement.
        answers.append(scheduler.answersPing(acknowledging: true, at: now + .milliseconds(100)))
        // A plain ping (the heartbeat of a client that does not acknowledge) is answered.
        answers.append(scheduler.answersPing(acknowledging: false, at: now + .milliseconds(200)))
        answers.append(scheduler.answersPing(acknowledging: true, at: now + .milliseconds(200) + OutboundScheduler.pongInterval))
        // An idle link always answers: a probe is never left without a reply.
        scheduler.acknowledge(Int64(scheduler.written), at: now + .seconds(3))
        answers.append(scheduler.answersPing(acknowledging: true, at: now + .seconds(3)))
        #expect(answers == [true, false, true, true, true])
        // A client that does not adapt always gets its pong.
        var older = slowScheduler(cuts: false)
        older.adaptsToSlowLinks = false
        let olderAnswers = [older.answersPing(acknowledging: true, at: now), older.answersPing(acknowledging: true, at: now)]
        #expect(olderAnswers == [true, true])
    }
}

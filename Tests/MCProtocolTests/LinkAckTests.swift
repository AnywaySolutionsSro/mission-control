import Foundation
import Testing
@testable import MCProtocol

@Suite struct LinkAckTests {
    @Test func aNonceCarriesTheBytesReceived() {
        for received: Int64 in [0, 1, 16_384, 5_000_000_000, LinkAck.receivedMask] {
            #expect(LinkAck.received(in: LinkAck.nonce(received: received, sequence: 7)) == received)
        }
        #expect(LinkAck.nonce(received: 10, sequence: 1) != LinkAck.nonce(received: 10, sequence: 2))
        #expect(LinkAck.nonce(received: 10, sequence: 1) > 0)
    }

    @Test func outOfRangeValuesStayWellFormed() {
        #expect(LinkAck.received(in: LinkAck.nonce(received: -5, sequence: 1)) == 0)
        #expect(LinkAck.received(in: LinkAck.nonce(received: LinkAck.receivedMask + 3, sequence: 1)) == 2)
        #expect(LinkAck.received(in: LinkAck.nonce(received: 9, sequence: LinkAck.sequenceMask + 5)) == 9)
    }

    @Test func anOlderClientsCounterAcknowledgesNothing() {
        for nonce: Int64 in [0, 1, 2, 4_096, Int64.max >> 2, -1, Int64.min] {
            #expect(LinkAck.received(in: nonce) == nil)
        }
    }

    @Test func theCounterAsksForAnAcknowledgementEverySixteenKilobytes() {
        var counter = ReceiveCounter()
        let due = [99, LinkAck.ackEveryBytes - 102, 0].map { counter.receive(lineBytes: $0) }
        #expect(due == [false, false, true])
        #expect(counter.received == Int64(LinkAck.ackEveryBytes))
        let first = counter.acknowledge()
        #expect(LinkAck.received(in: first) == Int64(LinkAck.ackEveryBytes))
        let dueAgain = counter.receive(lineBytes: 10)
        #expect(!dueAgain)
        let second = counter.acknowledge()
        let third = counter.acknowledge()
        #expect(second != first)
        #expect(third != second)
        #expect(LinkAck.received(in: second) == Int64(LinkAck.ackEveryBytes) + 11)
    }
}

@Suite struct PingerTests {
    private let start = ContinuousClock.now

    @Test func silenceIsMeasuredFromTheLastLineOrTheLastBytes() {
        var pinger = Pinger()
        #expect(!pinger.isSilent(for: .seconds(6), at: start + .seconds(100)))
        let due = pinger.heard(lineBytes: 10, at: start)
        #expect(!due)
        #expect(pinger.linesHeard == 1)
        #expect(pinger.lastHeard == start)
        #expect(!pinger.isSilent(for: .seconds(6), at: start + .milliseconds(5_999)))
        #expect(pinger.isSilent(for: .seconds(6), at: start + .seconds(6)))

        // Bytes of a line still arriving count once 2 KiB of them came; fewer do not, and
        // nor does a count that did not grow.
        #expect(Pinger.progressFloorBytes == 2_048)
        let few = pinger.progress(bytes: 2_047, at: start + .seconds(4))
        let enough = pinger.progress(bytes: 2_048, at: start + .seconds(5))
        let same = pinger.progress(bytes: 2_048, at: start + .seconds(9))
        let less = pinger.progress(bytes: 400, at: start + .seconds(9))
        let fewMore = pinger.progress(bytes: 4_000, at: start + .seconds(9))
        #expect([few, enough, same, less, fewMore] == [false, true, false, false, false])
        #expect(pinger.bytesSeen == 4_000)
        #expect(pinger.lastHeard == start + .seconds(5))
        #expect(pinger.isSilent(for: .seconds(6), at: start + .seconds(11)))
        // The floor is counted from the last time bytes counted, not from the last look.
        let again = pinger.progress(bytes: 4_096, at: start + .seconds(10))
        #expect(again)
        #expect(pinger.linesHeard == 1)
    }

    @Test func onlyTheNewestPingIsTimed() {
        var pinger = Pinger()
        let first = pinger.ping(at: start)
        let second = pinger.ping(at: start + .seconds(1))
        let late = pinger.answer(first, at: start + .seconds(2))
        #expect(late == nil)
        let roundTrip = pinger.answer(second, at: start + .milliseconds(1_040))
        #expect(roundTrip == .milliseconds(40))
        #expect(pinger.outstanding == nil)
        let again = pinger.answer(second, at: start + .seconds(3))
        #expect(again == nil)
    }

    /// The negotiation: plain counters for a host that did not announce `linkAck`, and no
    /// acknowledgement is ever due; acknowledging nonces for one that did.
    @Test func noncesAcknowledgeOnlyWhenTheHostAsked() {
        var plain = Pinger()
        let owedToAnOlderHost = plain.heard(lineBytes: 10 * LinkAck.ackEveryBytes, at: start)
        #expect(!owedToAnOlderHost)
        let counters = [plain.ping(at: start), plain.ping(at: start)]
        #expect(counters == [1, 2])
        #expect(counters.allSatisfy { LinkAck.received(in: $0) == nil })

        var acking = Pinger()
        acking.acknowledges = true
        let small = acking.heard(lineBytes: 10, at: start)
        let owed = acking.heard(lineBytes: LinkAck.ackEveryBytes, at: start)
        #expect([small, owed] == [false, true])
        let nonce = acking.ping(at: start)
        #expect(LinkAck.received(in: nonce) == Int64(LinkAck.ackEveryBytes) + 12)
    }

    /// Review round 3, I1: the acknowledgement carries the channel's own count when that is
    /// ahead of the finished lines, so the host sees a long line arriving. Never less than
    /// the lines counted, and never anything for a host that did not ask.
    @Test func anAcknowledgementCarriesTheBytesOfALineStillArriving() {
        var acking = Pinger()
        acking.acknowledges = true
        _ = acking.heard(lineBytes: 99, at: start)
        let midLine = acking.ping(at: start, channelBytes: 40_000)
        let behind = acking.ping(at: start, channelBytes: 50)
        #expect(LinkAck.received(in: midLine) == 40_000)
        #expect(LinkAck.received(in: behind) == 100)
        var plain = Pinger()
        let counter = plain.ping(at: start, channelBytes: 40_000)
        #expect(counter == 1)
        var receive = ReceiveCounter()
        _ = receive.receive(lineBytes: 9)
        let nonces = [receive.acknowledge(), receive.acknowledge(channelBytes: 500)]
        #expect(nonces.map(LinkAck.received) == [10, 500])
    }
}

/// Why the control channel's ssh runs with compression (audit finding 5): the JSON lines
/// repeat their keys, ids, paths and dates. If a format change ever makes the stream
/// incompressible, this says so.
@Suite struct ControlStreamCompressionTests {
    @Test func theJSONStreamShrinksSeveralTimesUnderZlib() throws {
        var stream = Data()
        for index in 0..<400 {
            let projects = (0..<5).map { ProjectInfo(name: "project-\($0)", path: "/Users/me/code/project-\($0)-\(index % 7)") }
            stream.append(try LineCodec.encode(ServerMessage.projects(projects)))
            stream.append(try LineCodec.encode(ServerMessage.event(seq: Int64(index), .sessionRemoved(id: "session-\(index)"))))
            stream.append(try LineCodec.encode(ServerMessage.timeline(sessionId: "session-\(index % 3)", items: [], reset: false)))
        }
        let compressed = try (stream as NSData).compressed(using: .zlib)
        #expect(stream.count >= 3 * compressed.length, "\(stream.count) → \(compressed.length)")
    }
}

/// N2 review: the client's step follows the link, so a host that keeps less than 16 KiB on
/// the way on a slow link is acknowledged within a tenth of a second.
@Suite struct AdaptiveAckTests {
    let start = ContinuousClock.now

    @Test func theStepIsATenthOfASecondOfTheLinkWithinItsBounds() {
        var counter = ReceiveCounter()
        #expect(counter.step == LinkAck.ackEveryBytes)
        // 2 KB/s: 400 bytes every 200 ms.
        for index in 0...3 { _ = counter.receive(lineBytes: 399, at: start + .milliseconds(200 * index)) }
        #expect(counter.step == LinkAck.minimumAckBytes)
        // 50 KB/s: 10 000 bytes in 200 ms.
        _ = counter.receive(lineBytes: 9_999, at: start + .milliseconds(800))
        #expect(counter.step == 5_000)
        // 1 MB/s: capped at the old step.
        _ = counter.receive(lineBytes: 199_999, at: start + .milliseconds(1_000))
        #expect(counter.step == LinkAck.ackEveryBytes)
    }

    @Test func anIdleGapIsNoSample() {
        var counter = ReceiveCounter()
        _ = counter.receive(lineBytes: 10, at: start)
        _ = counter.receive(lineBytes: 10, at: start + .seconds(5))
        #expect(counter.step == LinkAck.ackEveryBytes)
        // Within 200 ms: no sample yet either.
        _ = counter.receive(lineBytes: 10, at: start + .seconds(5) + .milliseconds(100))
        #expect(counter.step == LinkAck.ackEveryBytes)
        #expect(counter.unacknowledged == 33)
    }

    @Test func anAcknowledgementIsOwedForWhatMattersAndOnlyToAHostThatCounts() {
        var plain = Pinger()
        _ = plain.heard(lineBytes: 1_000, at: start)
        #expect(plain.unacknowledged == 0)
        #expect(!plain.owesAck(channelBytes: 5_000))
        // With an older host (no `HostFeature.adaptiveAck`) a pinger does not adapt.
        var older = Pinger()
        older.acknowledges = true
        #expect(!older.adapts)
        _ = older.heard(lineBytes: 1_000, at: start)
        #expect(!older.owesAck(channelBytes: 5_000))
        var pinger = Pinger()
        pinger.acknowledges = true
        pinger.adapts = true
        // A pong's worth is never owed.
        _ = pinger.heard(lineBytes: 40, at: start)
        #expect(!pinger.owesAck(channelBytes: 41))
        // Bytes of a line still arriving count.
        #expect(pinger.owesAck(channelBytes: 41 + Int64(LinkAck.minimumAckBytes)))
        let nonce = pinger.ping(at: start, channelBytes: 41 + Int64(LinkAck.minimumAckBytes))
        #expect(LinkAck.received(in: nonce) == 41 + Int64(LinkAck.minimumAckBytes))
        #expect(!pinger.owesAck(channelBytes: 41 + Int64(LinkAck.minimumAckBytes)))
        // The line, once whole, is not owed again.
        _ = pinger.heard(lineBytes: LinkAck.minimumAckBytes - 1, at: start)
        #expect(pinger.unacknowledged == 0)
        #expect(!pinger.owesAck(channelBytes: 0))
        #expect(pinger.step == LinkAck.ackEveryBytes)
    }
}

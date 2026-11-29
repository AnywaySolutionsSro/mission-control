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

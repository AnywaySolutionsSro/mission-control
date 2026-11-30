import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// N2: the writer squashes what waits in the push lane (`OutboxSquash`) and, for a client
/// that joins pieces, cuts long lines (`LineParts`).
@Suite(.timeLimit(.minutes(1))) struct WriterSquashTests {
    private let recorder = WriteRecorder()

    private func writer() -> (ClientWriter, Task<Void, Never>) {
        let writer = ClientWriter(write: recorder.write, log: { _ in }, pushBacklog: { _ in })
        return (writer, Task { await writer.run() })
    }

    private func append(_ offset: Int, _ text: String) -> ServerMessage {
        .timelineAppend(sessionId: "s", itemId: "m", offset: offset, text: text)
    }

    @Test func appendsWaitingInThePushLaneGoAsOne() async {
        let (writer, running) = writer()
        recorder.stall()
        #expect(await writer.push(.projects([]), lane: .push))
        #expect(await eventually { recorder.stalledWrites == 1 })
        #expect(await writer.push(append(0, "He"), lane: .push))
        #expect(await writer.push(append(2, "llo"), lane: .push))
        #expect(await writer.push(.inputState(sessionId: "s", clientId: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!, state: .delivered), lane: .push))
        recorder.release()
        #expect(await eventually { recorder.messages.count == 3 })
        #expect(recorder.messages == [
            .projects([]),
            .inputState(sessionId: "s", clientId: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!, state: .delivered),
            append(0, "Hello"),
        ])
        await writer.close()
        await running.value
    }

    @Test func aLongLineGoesInPiecesToAClientThatJoinsThem() async throws {
        let (writer, running) = writer()
        await writer.useLineParts()
        let long = ServerMessage.error(String(repeating: "\"x\" ", count: 20_000))
        #expect(await writer.push(long, lane: .push))
        // The event stream is never cut.
        let event = ServerMessage.event(seq: 1, .sessionRemoved(id: String(repeating: "s", count: 40_000)))
        #expect(await writer.push(event))
        #expect(await eventually { recorder.messages.count > 2 })
        let lines = recorder.messages
        #expect(lines.contains(event))
        var assembler = LineAssembler()
        var joined: [Data] = []
        for case .linePart(let id, let index, let last, let text) in lines {
            if let line = try assembler.take(id: id, index: index, last: last, text: text) { joined.append(line) }
        }
        #expect(try joined.map { try LineCodec.decode(ServerMessage.self, from: $0) } == [long])
        await writer.close()
        await running.value
    }

    @Test func anOlderClientGetsTheLongLineWhole() async {
        let (writer, running) = writer()
        let long = ServerMessage.error(String(repeating: "x", count: 40_000))
        #expect(await writer.send(long))
        #expect(await eventually { recorder.messages == [long] })
        await writer.close()
        await running.value
    }

    @Test func aSquashThatCannotBeEncodedLeavesTheLaneAsItWas() {
        var scheduler = OutboundScheduler()
        let first = append(0, "He")
        scheduler.enqueue(squashing: first, line: ControlServer.encode(first)!, in: .push, encode: ControlServer.encode)
        let second = append(2, "llo")
        scheduler.enqueue(squashing: second, line: ControlServer.encode(second)!, in: .push) { _ in nil }
        #expect(scheduler.count(in: .push) == 2)
        let lines = [scheduler.next(), scheduler.next()].compactMap { $0 }.map { try? LineCodec.decode(ServerMessage.self, from: $0) }
        #expect(lines == [first, second])
        // And one that would come out longer than a piece.
        scheduler.enqueue(squashing: first, line: ControlServer.encode(first)!, in: .push, encode: ControlServer.encode)
        scheduler.enqueue(squashing: second, line: ControlServer.encode(second)!, in: .push) { _ in Data(count: LineParts.splitAbove + 1) }
        #expect(scheduler.count(in: .push) == 2)
    }
}

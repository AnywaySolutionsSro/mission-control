import Foundation
import MCProtocol
import Testing
@testable import MCClient

/// Z3 I-1: a decision the host hands back to the client that decided (`decisionState`) is
/// delivered whatever the client's last seq, and never moves it, so a real event with the
/// next seq still arrives.
@Suite(.timeLimit(.minutes(1))) struct DecisionStateDeliveryTests {
    private static let record = DecisionRecord(
        id: UUID(uuidString: "00000000-0000-0000-0000-0000000000d1")!, sessionId: "s-1", requestId: "r-1",
        toolName: "Bash", headline: "Run a command", detail: "echo hi", status: .pending, decidedBy: nil, reason: nil,
        createdAt: Date(timeIntervalSince1970: 1_000), decidedAt: nil)

    private func connected() async -> (HostConnection, FakeChannel, AsyncStream<ServerMessage>.Iterator) {
        let channel = FakeChannel()
        let connection = HostConnection(makeChannel: { [script = ChannelScript([.channel(channel)])] in try await script.make() },
                                        sleep: { _ in })
        var states = connection.states.makeAsyncIterator()
        var messages = connection.messages.makeAsyncIterator()
        await connection.start()
        _ = await states.next(2)
        _ = await messages.next()
        return (connection, channel, messages)
    }

    /// The client is caught up: the refusal's record still arrives, and the seq stays.
    @Test func aRefusedVerdictsRecordArrivesWhenTheClientIsCaughtUp() async throws {
        var (connection, channel, messages) = await connected()
        let caughtUp = ServerMessage.event(seq: 7, .sessionRemoved(id: "s-0"))
        try channel.serve(caughtUp)
        #expect(await messages.next() == caughtUp)
        try channel.serve(.error("Not approved"))
        try channel.serve(.decisionState(Self.record))
        #expect(await messages.next(2) == [.error("Not approved"), .decisionState(Self.record)])
        #expect(await connection.lastSeq == 7)
        await connection.stop()
    }

    /// The race: the reply leaves before the event the host numbered next. The event is
    /// still delivered (a reply under that seq used to swallow it).
    @Test func aReplyAheadOfTheNextEventNeverSwallowsIt() async throws {
        var (connection, channel, messages) = await connected()
        try channel.serve(.event(seq: 7, .sessionRemoved(id: "s-0")))
        _ = await messages.next()
        let created = ServerMessage.event(seq: 8, .decisionCreated(Self.record))
        try channel.serve(.decisionState(Self.record))
        try channel.serve(created)
        #expect(await messages.next(2) == [.decisionState(Self.record), created])
        #expect(await connection.lastSeq == 8)
        await connection.stop()
    }
}

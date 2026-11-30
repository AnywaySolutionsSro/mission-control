import Foundation
import Testing
@testable import MCProtocol

/// A11: streamed answers, Stop and New conversation on the wire, and today's unattended work.
@Suite struct ThreadStreamingProtocolTests {
    static let id = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!

    @Test func theNewMessagesRoundTripAndNeedTheirFeature() throws {
        let client: [ClientMessage] = [
            .stopSupervisorTurn(thread: ThreadMessage.globalThread), .newSupervisorConversation(thread: "/p/demo"),
        ]
        for message in client {
            #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(message)) == message)
            #expect(message.requiredFeature == .supervisorStreaming)
            #expect(!message.isServed(by: [.supervisorAssistant, .assistantEdits]) && message.isServed(by: HostFeature.current))
        }
        #expect(client.map(\.supervisorThread) == [ThreadMessage.globalThread, "/p/demo"])
        #expect(ClientMessage.openSupervisor.supervisorThread == nil)
        let server: [ServerMessage] = [
            .threadDelta(thread: "/p/demo", messageId: Self.id, offset: 3, text: "lo"),
            .threadActivity(thread: "/p/demo", messageId: Self.id, activity: .tool(name: "read_file", phase: .running)),
            .threadActivity(thread: "/p/demo", messageId: Self.id, activity: .ended),
        ]
        for message in server {
            #expect(try LineCodec.decode(ServerMessage.self, from: LineCodec.encode(message)) == message)
        }
        #expect(ClientFeature.current.contains(.threadDeltas) && ClientFeature.named(in: ["threadDeltas"]) == [.threadDeltas])
    }

    @Test func anOlderPeerSkipsTheStreamAndAnOlderHostsBudgetHasNoToday() throws {
        let delta = try LineCodec.encode(ServerMessage.threadDelta(thread: "t", messageId: Self.id, offset: 0, text: "x"))
        #expect(String(decoding: delta, as: UTF8.self).hasPrefix(#"{"threadDelta""#))
        #expect(try LineCodec.decodeKnown(ServerMessage.self, from: Data(#"{"threadDeltaV2":{}}"#.utf8)) == nil)
        let older = Data(#"""
            {"state":"active","monthlyCapUSD":200,"spentUSD":1,"periodStart":0,"periodEnd":0}
            """#.utf8)
        #expect(try JSONDecoder().decode(SupervisorBudget.self, from: older).today == nil)
        let today = UnattendedToday(scheduledUSD: 0.5, scheduledCeilingUSD: 1.5, wakes: 2, maxWakes: 24)
        let budget = SupervisorBudget(
            state: .active, monthlyCapUSD: 200, spentUSD: 1, periodStart: .distantPast, periodEnd: .distantFuture, reason: nil,
            today: today)
        #expect(try JSONDecoder().decode(SupervisorBudget.self, from: JSONEncoder().encode(budget)) == budget)
        #expect(ThreadStreamWire.maxDraftBytes == 16 << 10 && ThreadStreamWire.maxToolNameBytes == 64)
    }
}

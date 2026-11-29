import Foundation
import Testing
@testable import MCProtocol

struct LingeringSessionsProtocolTests {
    private static let id = "AAAAAAAA-0000-4000-8000-0000000000A7"

    private static func item(_ n: Int = 1) -> LingeringSession {
        LingeringSession(
            id: "terminal:demo-\(n)", kind: .terminal, agent: .claude, name: "demo-\(n)", conversationId: id, cwd: "/tmp/demo")
    }

    @Test func bothMessagesTravel() throws {
        let server = ServerMessage.lingeringSessions([Self.item(), Self.item(2)])
        #expect(try LineCodec.decode(ServerMessage.self, from: LineCodec.encode(server)) == server)
        let client = ClientMessage.endLingeringSessions(ids: ["terminal:demo-1", "agent:x"])
        #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(client)) == client)
        let proven = ClientMessage.endLingeringSessions(
            ids: ["terminal:demo-1"], proof: PresenceProof(signedAt: Date(timeIntervalSince1970: 1_800_000_000), signature: Data([1, 2])))
        #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(proven)) == proven)
        for message in [ClientMessage.retryLingeringCheck, .skipLingeringCheck(), .skipLingeringCheck(proof: PresenceProof(signedAt: Date(timeIntervalSince1970: 1), signature: Data([3])))] {
            #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(message)) == message)
        }
        for failed in [true, false] {
            let state = ServerMessage.lingeringCheckFailed(failed)
            #expect(try LineCodec.decode(ServerMessage.self, from: LineCodec.encode(state)) == state)
        }
        let skip = PresenceStatement.skipLingeringCheck.message(signedAt: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(String(decoding: skip, as: UTF8.self) == "mc-presence-1|lingering-skip|1800000000")
    }

    @Test func aProofOfAnEndFitsOnlyItsIds() {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let one = PresenceStatement.endLingering(ids: ["terminal:a", "terminal:b"]).message(signedAt: at)
        #expect(String(decoding: one, as: UTF8.self).hasPrefix("mc-presence-1|lingering-end|"))
        #expect(one != PresenceStatement.endLingering(ids: ["terminal:b", "terminal:a"]).message(signedAt: at))
        #expect(one != PresenceStatement.endLingering(ids: ["terminal:a\u{0}terminal:b"]).message(signedAt: at))
        #expect(one != PresenceStatement.endLingering(ids: ["terminal:a"]).message(signedAt: at))
    }

    @Test func whatIsShownIsCleanedAndBounded() {
        let item = LingeringSession(
            id: String(repeating: "i", count: 400), kind: .agent, agent: .codex, name: "\u{1B}[31mred\u{202E}" + String(repeating: "n", count: 200),
            conversationId: "not-a-uuid", cwd: "\u{7}")
        #expect(item.id.utf8.count == LingeringSession.maxIdBytes)
        #expect(!item.name.contains("\u{1B}") && !item.name.contains("\u{202E}"))
        #expect(item.name.count <= LingeringSession.maxNameLength + 1)
        #expect(item.conversationId == nil)
        #expect(item.cwd == nil)
        #expect(Self.item().conversationId == Self.id.lowercased())
        #expect(LingeringSession(id: "a", kind: .terminal, agent: .claude, name: "\u{1B}", conversationId: nil, cwd: nil).name == "session")
        #expect(LingeringSession.bounded((0..<100).map(Self.item)).count == LingeringSession.maxCount)
    }

    @Test func aNewerHostsKindIsShownAndAnInvalidIdIsRefused() throws {
        let newer = #"{"id":"x:1","kind":"pane","agent":"gemini","name":"n"}"#
        let item = try JSONDecoder().decode(LingeringSession.self, from: Data(newer.utf8))
        #expect(item.kind == .unknown && item.agent == .unknown)
        #expect(item.conversationId == nil && item.cwd == nil)
        for id in ["", String(repeating: "i", count: LingeringSession.maxIdBytes + 1)] {
            let line = #"{"id":"\#(id)","kind":"terminal","agent":"claude","name":"n"}"#
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(LingeringSession.self, from: Data(line.utf8)) }
        }
    }
}

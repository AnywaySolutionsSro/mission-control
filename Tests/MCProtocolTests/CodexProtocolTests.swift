import Foundation
import Testing
@testable import MCProtocol

/// `startSession` names its agent; a client that predates it sends none, and an agent
/// this version does not know decodes as `.unknown` (which the host refuses).
struct CodexProtocolTests {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try LineCodec.decode(type, from: Data(json.utf8))
    }

    private func encoded<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try LineCodec.encode(value), as: UTF8.self)
    }

    @Test(arguments: [AgentKind?.none, .claude, .codex])
    func startSessionRoundTrips(_ agent: AgentKind?) throws {
        let message = ClientMessage.startSession(projectPath: "/p", prompt: "go on", permissionMode: .bypass, agent: agent)
        #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(message)) == message)
    }

    @Test func theWireShapeIsStable() throws {
        #expect(try encoded(ClientMessage.startSession(projectPath: "/p", prompt: nil, agent: .codex))
            == #"{"startSession":{"agent":"codex","projectPath":"/p"}}"# + "\n")
        #expect(!(try encoded(ClientMessage.startSession(projectPath: "/p", prompt: nil))).contains("agent"))
    }

    @Test func olderAndNewerClientsDecode() throws {
        #expect(try decode(ClientMessage.self, #"{"startSession":{"projectPath":"/p","permissionMode":"rules"}}"#)
            == .startSession(projectPath: "/p", prompt: nil, permissionMode: .rules, agent: nil))
        #expect(try decode(ClientMessage.self, #"{"startSession":{"projectPath":"/p","agent":"gemini"}}"#)
            == .startSession(projectPath: "/p", prompt: nil, agent: .unknown))
        #expect(throws: DecodingError.self) {
            try decode(ClientMessage.self, #"{"startSession":{"projectPath":"/p","agent":7}}"#)
        }
    }
}

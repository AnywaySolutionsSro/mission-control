import Foundation
import Testing
@testable import MCProtocol

struct AgentKindTests {
    @Test func rawValuesAreStable() {
        #expect(AgentKind.allCases == [.claude, .codex])
        #expect(AgentKind.claude.rawValue == "claude")
        #expect(AgentKind.codex.rawValue == "codex")
    }

    @Test func sessionDefaultsToClaude() {
        #expect(Fixtures.session.agent == .claude)
    }

    @Test func sessionRoundTripsItsAgent() throws {
        let session = SessionInfo(
            id: "s-2", name: "beta", projectPath: "/p/beta", status: .idle,
            lastActivity: Fixtures.date, task: nil, agent: .codex
        )
        let data = try LineCodec.encode(session)
        #expect(String(decoding: data, as: UTF8.self).contains(#""agent":"codex""#))
        #expect(try LineCodec.decode(SessionInfo.self, from: data.dropLast()) == session)
    }

    @Test func missingAgentDecodesAsClaude() throws {
        let json = #"{"id":"s-3","name":"gamma","projectPath":"/p/gamma","status":"idle","lastActivity":0,"task":null}"#
        let session = try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
        #expect(session.agent == .claude)
        #expect(session.name == "gamma")
        #expect(session.task == nil)
    }

    @Test func unknownAgentIsRejected() {
        let json = #"{"id":"s-4","name":"delta","projectPath":"/p/d","status":"idle","lastActivity":0,"agent":"gemini"}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(SessionInfo.self, from: Data(json.utf8))
        }
    }
}

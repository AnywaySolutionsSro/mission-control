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

    @Test func theNewHookKindsRoundTrip() throws {
        for kind in [HookKind.sessionStart, .preToolUse] {
            let envelope = HookEnvelope(kind: kind, sessionId: "s", requestId: UUID(), payload: .object([:]))
            #expect(try LineCodec.decode(HookEnvelope.self, from: LineCodec.encode(envelope)).kind == kind)
        }
        #expect(HookKind.sessionStart.rawValue == "sessionStart")
        #expect(HookKind.preToolUse.rawValue == "preToolUse")
    }
}

struct CodexTranscriptPathTests {
    private let home = "/Users/tester"
    private let good = "/Users/tester/.codex/sessions/2026/11/28/rollout-2026-11-28T11-55-13-0199a1b2.jsonl"

    @Test func aRolloutUnderTheSessionsDirectoryIsAccepted() {
        #expect(CodexTranscriptPath.validated(good, home: home) == good)
        #expect(CodexTranscriptPath.validated(good, home: home + "/") == good)
        #expect(CodexTranscriptPath.validated("~/.codex/sessions/2026/11/28/rollout-x.jsonl", home: home)
            == "/Users/tester/.codex/sessions/2026/11/28/rollout-x.jsonl")
        #expect(CodexTranscriptPath.validated("/Users/tester/.codex/sessions/rollout-x.jsonl", home: home) != nil)
    }

    @Test(arguments: [
        "",
        "relative/rollout-x.jsonl",
        "/Users/tester/.codex/auth.json",
        "/Users/tester/.codex/sessions/../auth.json",
        "/Users/tester/.codex/sessions/2026/../../config.toml",
        "/Users/tester/.codex/sessions/./rollout-x.jsonl",
        "/Users/tester/.codex/sessions//rollout-x.jsonl",
        "/Users/tester/.codex/sessions/2026/",
        "/Users/tester/.codex/sessions/2026/other.jsonl",
        "/Users/tester/.codex/sessions/2026/rollout-.jsonl",
        "/Users/tester/.codex/sessions/2026/rollout-x.json",
        "/Users/tester/.codex/sessions/2026/rollout-x.jsonl/",
        "/Users/tester/.codex/sessions/2026/rollout-x\n.jsonl",
        "/Users/tester/.codex/sessions/2026/rollout-x\u{85}.jsonl",
        "/Users/other/.codex/sessions/2026/rollout-x.jsonl",
        "/Users/testerx/.codex/sessions/rollout-x.jsonl",
        "/Users/tester/.codex/sessions-old/rollout-x.jsonl",
        "~other/.codex/sessions/rollout-x.jsonl",
    ])
    func everythingElseIsRefused(_ path: String) {
        #expect(CodexTranscriptPath.validated(path, home: home) == nil)
    }

    @Test func oversizeAndBadHomesAreRefused() {
        let long = "/Users/tester/.codex/sessions/" + String(repeating: "a/", count: 600) + "rollout-x.jsonl"
        #expect(CodexTranscriptPath.validated(long, home: home) == nil)
        // A `~/` expansion that grows past the cap.
        let tilde = "~/.codex/sessions/" + String(repeating: "b", count: 990) + "/rollout-x.jsonl"
        #expect(tilde.utf8.count <= CodexTranscriptPath.maxBytes)
        #expect(CodexTranscriptPath.validated(tilde, home: home) == nil)
        #expect(CodexTranscriptPath.validated(good, home: "relative") == nil)
        // Canonically equivalent but different bytes is a different directory.
        #expect(CodexTranscriptPath.validated("/Users/te\u{301}/.codex/sessions/rollout-x.jsonl", home: "/Users/t\u{E9}") == nil)
    }
}

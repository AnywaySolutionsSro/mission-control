import Foundation
import Testing
@testable import MCProtocol

/// L1: the session lifecycle messages round-trip, and older peers' messages still decode.
struct LifecycleProtocolTests {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try LineCodec.decode(type, from: Data(json.utf8))
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        let data = try LineCodec.encode(value)
        #expect(try LineCodec.decode(T.self, from: data.dropLast()) == value)
    }

    static let date = Date(timeIntervalSince1970: 1_800_000_000)

    static let status = AgentStatus(
        agent: .codex, installed: true, usable: true, path: "/Users/me/.local/bin/codex", version: "0.172.0",
        loggedIn: false, loginExpiresAt: date, updateAvailable: true, latestVersion: "0.173.0",
        models: [AgentModelOption(id: "gpt-6.2-sol", label: "GPT 6.2 Sol", efforts: ["low", "high"], defaultEffort: "low")],
        defaultModel: "gpt-6.2-sol", defaultEffort: "high", isDefault: false)

    @Test func everyClientMessageRoundTrips() throws {
        let messages: [ClientMessage] = [
            .startSession(projectPath: "/p", prompt: "go now", permissionMode: .bypass, model: "opus", effort: "high"),
            .listAgents,
            .listConversations(projectPath: "/p"),
            .setSessionModel(sessionId: "s", model: nil, effort: "max"),
            .restartSession(sessionId: "s"),
            .resumeConversation(
                projectPath: "/p", agent: .claude, conversationId: "c", permissionMode: .acceptEdits, model: "sonnet",
                effort: "low"),
            .beginLogin(agent: .claude),
            .submitLoginCode(agent: .claude, code: "abc#def"),
            .cancelLogin(agent: .codex),
            .updateAgent(agent: .codex),
            .updateAgent(agent: .codex, facts: "0.172.1->0.172.3"),
        ]
        for message in messages { try roundTrip(message) }
        // An older client's update, without facts, reads as one from Settings.
        let old = Data(#"{"updateAgent":{"agent":"codex"}}"#.utf8)
        #expect(try LineCodec.decode(ClientMessage.self, from: old) == .updateAgent(agent: .codex, facts: nil))
    }

    @Test func everyServerMessageRoundTrips() throws {
        let messages: [ServerMessage] = [
            .agentInventory([Self.status]),
            .conversations(
                projectPath: "/p",
                items: [ConversationSummary(id: "c", agent: .codex, firstPrompt: "fix it", modifiedAt: Self.date)]),
            .sessionLifecycle(SessionLifecycleState(
                sessionId: "s", needsLogin: true, model: "opus", effort: nil, restartAvailable: true, busy: false)),
            .loginPrompt(agent: .codex, url: "https://auth.openai.com/codex/device", userCode: "AB12-CD345", expiresAt: Self.date),
            .loginCompleted(agent: .claude),
            .loginFailed(agent: .claude, reason: "timed out"),
            .agentUpdate(agent: .codex, phase: .succeeded, message: "done"),
        ]
        for message in messages { try roundTrip(message) }
    }

    @Test func anOlderClientsStartSessionHasNoModelOrEffort() throws {
        let message = try decode(ClientMessage.self, #"{"startSession":{"projectPath":"/p","prompt":null}}"#)
        #expect(message == .startSession(projectPath: "/p", prompt: nil, permissionMode: nil, model: nil, effort: nil))
    }

    @Test func aResumeWithoutTheOptionalFieldsDecodes() throws {
        let message = try decode(
            ClientMessage.self, #"{"resumeConversation":{"projectPath":"/p","agent":"codex","conversationId":"c"}}"#)
        #expect(message == .resumeConversation(projectPath: "/p", agent: .codex, conversationId: "c"))
    }

    @Test func anUnknownUpdatePhaseOrAgentIsNeutral() throws {
        let message = try decode(
            ServerMessage.self, #"{"agentUpdate":{"agent":"gemini","phase":"rolledBack","message":null}}"#)
        #expect(message == .agentUpdate(agent: .unknown, phase: .unknown, message: nil))
    }
}

import Foundation
import Testing
@testable import MCProtocol

/// SEC2: the statements for text a laptop sends are bound to the exact text, session, folder
/// and mode.
struct PresenceStatementSEC2Tests {
    private let at = Date(timeIntervalSince1970: 1_000)

    @Test func aMessageStatementIsBoundToItsSessionAndText() {
        let signed = PresenceStatement.message(sessionId: "s", text: "/config").message(signedAt: at)
        let expected = ["mc-presence-1", "message", PresenceStatement.hash("s"), PresenceStatement.hash("/config"), "1000"]
        #expect(signed == Data(expected.joined(separator: "|").utf8))
        #expect(PresenceStatement.message(sessionId: "s", text: "/config ").message(signedAt: at) != signed)
        #expect(PresenceStatement.message(sessionId: "t", text: "/config").message(signedAt: at) != signed)
    }

    @Test func aStartPromptStatementIsBoundToItsFolderModeAndPrompt() {
        let signed = PresenceStatement.startPrompt(projectPath: "/p", mode: .rules, prompt: "@/etc x").message(signedAt: at)
        let expected = ["mc-presence-1", "start-prompt", "rules", "claude", PresenceStatement.hash("/p"), PresenceStatement.hash("@/etc x"),
                        PresenceStatement.hash("-\u{0}-\u{0}-"), "1000"]
        #expect(signed == Data(expected.joined(separator: "|").utf8))
        let fallback = PresenceStatement.startPrompt(projectPath: "/p", mode: nil, prompt: "@/etc x").message(signedAt: at)
        #expect(String(decoding: fallback, as: UTF8.self).contains("|default|"))
        #expect(PresenceStatement.startPrompt(projectPath: "/p", mode: .plan, prompt: "@/etc x").message(signedAt: at) != signed)
        // SEC1: the agent is bound too.
        #expect(PresenceStatement.startPrompt(projectPath: "/p", mode: .rules, agent: .codex, prompt: "@/etc x").message(signedAt: at) != signed)
        // SEC4: the checkout, model and effort too, each on its own.
        let runs = [
            PresenceStatement.startPrompt(projectPath: "/p", mode: .rules, prompt: "@/etc x", isolation: .worktree),
            .startPrompt(projectPath: "/p", mode: .rules, prompt: "@/etc x", model: "opus"),
            .startPrompt(projectPath: "/p", mode: .rules, prompt: "@/etc x", effort: "high"),
        ].map { $0.message(signedAt: at) }
        #expect(Set(runs + [signed]).count == 4)
    }
}

import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The correctness review's fixes (R2 I-1, I-5, I-6, M-8) and the live footers (V1 M2).
@Suite struct CorrectnessFixTests {

    // MARK: M-8 — a background call after Stop

    // MARK: I-6 — a relaunched session is live again

    @Test func aSessionWaitingOnTheUserKeepsWaitingWhenItStartsAgain() async throws {
        try await withHarness { h in
            try h.addSession(status: .waitingOnMe)
            _ = await h.engine.handleHook(h.event(.sessionStart, payload: ["source": .string("clear")]))
            #expect(try h.session()?.status == .waitingOnMe)
            // A compaction goes on with the turn: nothing changes.
            try h.addSession(status: .done)
            _ = await h.engine.handleHook(h.event(.sessionStart, payload: ["source": .string("compact")]))
            #expect(try h.session()?.status == .done)
        }
    }

    @Test func aLaunchThatCannotBeStoredIsOnlyLogged() async throws {
        let lines = LogRecorder()
        let h = try EngineHarness(log: lines.record)
        defer { h.cleanup() }
        try h.addSession()
        try h.breakUpdates("sessions")
        await h.engine.noteConversation(of: "s-1", conversationId: "1a2b3c4d-0000-4000-8000-00000000beef")
        #expect(lines.all.contains { $0.contains("storing how session s-1 was launched failed") })
    }

    // MARK: V1 M2 — the mode footers of Claude Code 2.1.332

    @Test(arguments: [
        "⏸ manual mode on · ← for agents", "⏵⏵ accept edits on (shift+tab to cycle)", "⏸ plan mode on",
        "⏵⏵ bypass permissions on", "⏵⏵ auto mode on", "don't ask on", "esc to interrupt",
    ])
    func everyModeFooterIsClaudeAtItsPrompt(_ footer: String) {
        #expect(PaneScreen("> \n" + footer).looksBusy)
    }

    @Test func onlyTheInterruptHintMeansClaudeIsWorking() {
        #expect(PaneScreen("⏸ manual mode on · esc to interrupt · ctrl+t to hide tasks").looksWorking)
        #expect(!PaneScreen("⏸ manual mode on · ← for agents").looksWorking)
        #expect(!PaneScreen("Unknown screen").looksBusy)
    }
}

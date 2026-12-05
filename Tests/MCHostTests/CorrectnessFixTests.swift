import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The correctness review's fixes (R2 I-6).
@Suite struct CorrectnessFixTests {

    // MARK: I-6 — a relaunched session is live again

    @Test func aLaunchThatCannotBeStoredIsOnlyLogged() async throws {
        let lines = LogRecorder()
        let h = try EngineHarness(log: lines.record)
        defer { h.cleanup() }
        try h.addSession()
        try h.breakUpdates("sessions")
        await h.engine.noteConversation(of: "s-1", conversationId: "1a2b3c4d-0000-4000-8000-00000000beef")
        #expect(lines.all.contains { $0.contains("storing how session s-1 was launched failed") })
    }
}

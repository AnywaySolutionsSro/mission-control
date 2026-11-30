import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// CDX1: resuming a saved Codex conversation in a folder Codex does not trust, with each
/// permission mode. The launch spec says "trusted" (the engine has no say of its own); Codex's
/// own record says otherwise, and that is what holds.
@Suite(.timeLimit(.minutes(1))) struct CodexUntrustedResumeTests {
    typealias H = CodexHarness

    static func resume(_ mode: PermissionMode) -> CodexHarness {
        let reply = CodexStep.reply([
            "thread": ["id": .string(H.thread), "cliVersion": "0.172.0"], "model": "gpt-6.2-astra",
            "sandbox": ["type": "readOnly", "networkAccess": false],
        ])
        let steps = Array(AgentScript.fixture("codex/handshake-trusted").steps.prefix(7))
            + [CodexStep.reply(H.trustRead([H.cwd: "untrusted"])), CodexStep.expect("thread/resume"), reply]
            + AgentScript.fixture("codex/handshake-reads").steps
        return H.make([], then: steps, folderTrusted: true, mode: mode, conversation: .resume(id: H.thread))
    }

    @Test(arguments: [PermissionMode.rules, .acceptEdits, .plan])
    func aResumeThatAsksLoadsReadOnly(_ mode: PermissionMode) async throws {
        let harness = Self.resume(mode)
        try await harness.session.start()
        let load = try #require(harness.written.first { $0["method"] == "thread/resume" })
        #expect(load["params"]?["sandbox"] == "read-only")
        #expect(load["params"]?["threadId"] == .string(H.thread))
        await harness.events.wait { $0.contains { if case .ready = $0 { true } else { false } } }
        let ready = harness.events.all.compactMap { event -> PermissionMode? in
            if case .ready(let ready) = event { ready.mode } else { nil }
        }
        // An untrusted folder accepts no edits by itself: what runs is said as it is.
        #expect(ready == [mode == .acceptEdits ? .rules : mode])
        _ = await harness.session.stop()
    }

    @Test func allowEverythingIsRefusedBeforeTheThreadIsLoaded() async {
        let harness = Self.resume(.bypass)
        await #expect(throws: AgentFailure.refused(CodexSession.untrustedFolder)) { try await harness.session.start() }
        #expect(!harness.methods.contains("thread/resume"))
        #expect(harness.transport.inner.stopCalls == 1)
        #expect(HostEngine.startFailureReason(AgentFailure.refused(CodexSession.untrustedFolder)) == .untrustedFolder)
    }
}

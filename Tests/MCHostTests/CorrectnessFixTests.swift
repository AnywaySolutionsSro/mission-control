import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The correctness review's fixes (R2 I-1, I-5, I-6, M-8) and the live footers (V1 M2).
@Suite struct CorrectnessFixTests {
    private static let settleFast = DialogTiming(
        pollInterval: .milliseconds(1), launchPolls: 0, stallAfter: 10, interruptSettle: .milliseconds(1))

    private static func screen(_ text: String) -> @Sendable ([String]) -> ProcessResult {
        { args in
            ProcessResult(status: 0, stdout: Data((args.first == "capture-pane" ? text : "").utf8), stderr: Data())
        }
    }

    // MARK: I-1 — an interrupt ends the turn

    @Test func aToolCallTheUserInterruptedEndsTheTurn() async throws {
        try await withHarness { h in
            try h.addSession(status: .working)
            _ = await h.engine.handleHook(h.event(.postToolUseFailure, payload: ["is_interrupt": .bool(true)]))
            #expect(try h.session()?.status == .idle)
            // An ordinary failure goes on with the turn.
            try h.addSession(status: .waitingOnMe)
            _ = await h.engine.handleHook(h.event(.postToolUseFailure, payload: ["is_interrupt": .bool(false)]))
            #expect(try h.session()?.status == .working)
            // An interrupt reported for a session that is not working changes nothing.
            try h.addSession(status: .done)
            _ = await h.engine.handleHook(h.event(.postToolUseFailure, payload: ["is_interrupt": .bool(true)]))
            #expect(try h.session()?.status == .done)
        }
    }

    @Test func aStoreFailureAtAnInterruptIsLogged() async throws {
        let lines = LogRecorder()
        let h = try EngineHarness(log: lines.record)
        defer { h.cleanup() }
        try h.addSession(status: .working)
        try h.store.rawDatabase.execute("DROP TABLE sessions")
        _ = await h.engine.handleHook(h.event(.postToolUseFailure, payload: ["is_interrupt": .bool(true)]))
        #expect(lines.all.contains { $0.contains("updating a session failed") })
    }

    @Test func afterAnInterruptAnIdleScreenEndsTheTurn() async throws {
        let h = try EngineHarness(respond: Self.screen("> \n⏸ manual mode on · ← for agents"), dialogTiming: Self.settleFast)
        defer { h.cleanup() }
        try h.addSession(status: .working)
        #expect(await h.engine.handle(.interrupt(sessionId: "s-1")).isEmpty)
        #expect(h.runner.calls.contains { $0.first == "send-keys" && $0.last == "Escape" })
        #expect(await eventually { (try? h.session()?.status) == .idle })
    }

    @Test func afterAnInterruptAWorkingScreenKeepsTheSessionWorking() async throws {
        let h = try EngineHarness(
            respond: Self.screen("✻ Thinking…\n⏸ manual mode on · esc to interrupt"), dialogTiming: Self.settleFast)
        defer { h.cleanup() }
        try h.addSession(status: .working)
        #expect(await h.engine.handle(.interrupt(sessionId: "s-1")).isEmpty)
        #expect(await eventually { h.runner.calls.contains { $0.first == "capture-pane" } })
        try await Task.sleep(for: .milliseconds(20))
        #expect(try h.session()?.status == .working)
    }

    @Test func anUnreadablePaneAfterAnInterruptIsOnlyLogged() async throws {
        let lines = LogRecorder()
        let h = try EngineHarness(
            respond: { args in ProcessResult(status: args.first == "capture-pane" ? 1 : 0, stdout: Data(), stderr: Data()) },
            log: lines.record, dialogTiming: Self.settleFast)
        defer { h.cleanup() }
        try h.addSession(status: .working)
        #expect(await h.engine.handle(.interrupt(sessionId: "s-1")).isEmpty)
        #expect(await eventually { lines.all.contains { $0.contains("after the interrupt") } })
        #expect(try h.session()?.status == .working)
    }

    @Test func aCodexInterruptNeverReadsThePane() async throws {
        let h = try EngineHarness(respond: Self.screen("idle"), dialogTiming: Self.settleFast)
        defer { h.cleanup() }
        try h.store.upsert(SessionInfo(
            id: "cx", name: "mc-demo-cx", projectPath: h.projectPath, status: .working, lastActivity: h.clock.now,
            task: nil, agent: .codex))
        // Codex awaits its first hook before any input; a hook says it is past its dialogs.
        _ = await h.engine.handleHook(h.event(.userPromptSubmit, session: "cx"))
        #expect(await h.engine.handle(.interrupt(sessionId: "cx")).isEmpty)
        try await Task.sleep(for: .milliseconds(20))
        #expect(!h.runner.calls.contains { $0.first == "capture-pane" })
    }

    @Test func aSessionThatEndsBeforeTheCheckIsLeftAlone() async throws {
        let h = try EngineHarness(respond: Self.screen("idle"), dialogTiming: Self.settleFast)
        defer { h.cleanup() }
        let session = try h.addSession(status: .working)
        try h.store.removeSession(id: session.id)
        await h.engine.checkInterrupted(session)
        #expect(try h.session() == nil)
    }

    // MARK: M-8 — a background call after Stop

    @Test func aBackgroundCallThatEndsAfterStopKeepsTheSessionIdle() async throws {
        try await withHarness { h in
            try h.addSession(status: .idle)
            _ = await h.engine.handleHook(h.event(.postToolUse))
            _ = await h.engine.handleHook(h.event(.postToolUseFailure))
            #expect(try h.session()?.status == .idle)
            // A new prompt or a tool about to run is a turn again.
            _ = await h.engine.handleHook(h.event(.preToolUse))
            #expect(try h.session()?.status == .working)
        }
    }

    // MARK: I-6 — a relaunched session is live again

    @Test(arguments: [SessionStatus.done, .errored, .interrupted, .working])
    func aSessionThatStartsAgainWaitsForAPrompt(_ status: SessionStatus) async throws {
        try await withHarness { h in
            try h.addSession(status: status)
            _ = await h.engine.handleHook(h.event(.sessionStart, payload: ["source": .string("resume")]))
            #expect(try h.session()?.status == .idle)
        }
    }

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

    @Test func theExitOfARelaunchDoesNotEndTheSession() async throws {
        try await withLifecycle { h in
            let session = try await h.addSession()
            await h.engine.setBusy(true, session)
            _ = await h.engine.handleHook(HookEnvelope(
                kind: .sessionEnd, sessionId: session.id, requestId: UUID(),
                payload: .object(["reason": .string("prompt_input_exit")])))
            #expect(try h.store.sessions().first?.status == .idle)
            await h.engine.setBusy(false, session)
            _ = await h.engine.handleHook(HookEnvelope(
                kind: .sessionEnd, sessionId: session.id, requestId: UUID(),
                payload: .object(["reason": .string("prompt_input_exit")])))
            #expect(try h.store.sessions().first?.status == .done)
        }
    }

    @Test func aModelChangeAfterClearResumesTheCurrentConversation() async throws {
        try await withLifecycle { h in
            let session = try await h.addSession(launch: SessionLaunch(sessionId: Fake.claudeId, conversationId: Fake.claudeId))
            let next = "1a2b3c4d-0000-4000-8000-00000000beef"
            _ = await h.engine.handleHook(HookEnvelope(
                kind: .sessionStart, sessionId: session.id, requestId: UUID(),
                payload: .object(["session_id": .string(next), "source": .string("clear")])))
            #expect(await h.engine.handle(.setSessionModel(sessionId: session.id, model: "opus", effort: nil)).isEmpty)
            let respawn = try #require(h.tmux.calls.first { $0.first == "respawn-pane" })
            #expect(respawn.contains(next))
            #expect(!respawn.contains(Fake.claudeId))
            #expect(try h.store.sessions().first?.status == .idle)
        }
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

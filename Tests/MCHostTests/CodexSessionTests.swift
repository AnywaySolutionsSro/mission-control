import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

private let codex = "/opt/codex/bin/codex"

/// Collects the engine's log lines.
private final class LogLines: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    func append(_ line: String) { lines.withLock { $0.append(line) } }
}

private func withCodexHarness(
    codexPath: String? = codex,
    _ body: (EngineHarness, LogLines) async throws -> Void
) async throws {
    let log = LogLines()
    let harness = try EngineHarness(log: { if !isFlowLog($0) { log.append($0) } }, codexPath: codexPath)
    defer { harness.cleanup() }
    try await body(harness, log)
}

private let home = FileManager.default.homeDirectoryForCurrentUser.path
private let rollout = home + "/.codex/sessions/2026/11/28/rollout-2026-11-28T11-55-13-0199.jsonl"

/// What is left of the terminal engine for Codex sessions: a session without a drive needs
/// its terminal until its first hook arrives.
@Suite struct CodexSessionTests {
    @Test func anUnknownAgentOrAMissingCodexIsRefused() async throws {
        try await withCodexHarness { h, _ in
            #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, agent: .unknown)) == [.error("unknown agent")])
        }
        try await withCodexHarness(codexPath: nil) { h, _ in
            #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, agent: .codex)) == [.error("codex not found")])
            let stored = try h.store.sessions()
            #expect(stored.isEmpty)
            #expect(h.runner.calls.isEmpty)
        }
    }

    @Test func aBadHookPathFailsTheStartWithoutASession() async throws {
        try await withCodexHarness { h, _ in
            let engine = HostEngine(
                store: h.store, rules: .init(home: HostEngine.noHome), tmux: TmuxController(runner: h.runner, tmux: URL(fileURLWithPath: "/t"), server: "mc-fake"),
                notifier: nil, paths: h.paths, config: h.config, hookBinary: URL(fileURLWithPath: "/a\nb"),
                clock: { Date() }, gitTools: .none, hookProcesses: FakeHookProcesses(), git: .none(hostRoot: h.paths.root), review: ChangeReview.none, agentEnvironment: { [:] })
            #expect(await engine.handle(
                .startSession(projectPath: h.projectPath, prompt: nil, agent: .codex)) == [.error("could not start session")])
            let stored = try h.store.sessions()
            #expect(stored.isEmpty)
        }
    }

    @Test func aCodexSessionNeedsTheTerminalUntilItsFirstHook() async throws {
        try await withCodexHarness { h, _ in
            _ = await h.startInTerminal(prompt: nil, mode: .rules, agent: .codex)
            let id = try #require(try h.store.sessions().first?.id)
            #expect(await h.engine.needsTerminal(sessionId: id))
            // Typing could answer a trust dialog: refused, and nothing reaches tmux.
            let before = h.runner.calls.count
            #expect(await h.engine.handle(.sendText(sessionId: id, text: "")) == [.error("empty message")])
            #expect(await h.engine.handle(.sendText(sessionId: id, text: "yes")) == [.error("session needs the terminal")])
            // An interrupt is no Escape typed into the pane any more: with no agent, no turn.
            #expect(await h.engine.handle(.interrupt(sessionId: id)) == [.error(HostEngine.noTurnReason)])
            #expect(h.runner.calls.count == before)

            _ = await h.engine.handleHook(h.event(.stop, session: id))
            #expect(await h.engine.needsTerminal(sessionId: id) == false)
            #expect(await h.engine.needsTerminal(sessionId: "nope") == false)
        }
    }

    /// A path that passes the lexical check goes on to the timeline service, which has the
    /// last word (here there is none, so it is ignored and said so).
    @Test func sessionStartReportsAValidatedTranscript() async throws {
        try await withCodexHarness { h, log in
            _ = await h.startInTerminal(prompt: nil, mode: .rules, agent: .codex)
            let id = try #require(try h.store.sessions().first?.id)
            _ = await h.engine.handleHook(h.event(.sessionStart, session: id, payload: ["transcript_path": .string(rollout)]))
            #expect(log.all.contains("host: ignored a transcript path for session \(id)"))
            #expect(await h.engine.needsTerminal(sessionId: id) == false)

            for bad: JSONValue in [.string("a\nb"), .string(""), .number(1)] {
                _ = await h.engine.handleHook(h.event(.sessionStart, session: id, payload: ["transcript_path": bad]))
            }
            _ = await h.engine.handleHook(h.event(.sessionStart, session: id))
            #expect(log.all.filter { $0.contains("without a usable transcript path") }.count == 4)
            #expect(log.all.filter { $0.contains("ignored a transcript path") }.count == 1)
        }
    }

    @Test func preToolUseMarksACodexSessionWorkingUnlessItWaitsOnTheUser() async throws {
        try await withCodexHarness { h, _ in
            _ = await h.startInTerminal(prompt: nil, mode: .rules, agent: .codex)
            let id = try #require(try h.store.sessions().first?.id)
            _ = await h.engine.handleHook(h.event(.stop, session: id))
            #expect(try h.session(id)?.status == .idle)
            _ = await h.engine.handleHook(h.event(.preToolUse, session: id, payload: ["tool_name": .string("Bash")]))
            #expect(try h.session(id)?.status == .working)

            let waiting = try h.session(id)!.with(status: .waitingOnMe, lastActivity: h.clock.now)
            try h.store.upsert(waiting)
            _ = await h.engine.handleHook(h.event(.preToolUse, session: id))
            #expect(try h.session(id)?.status == .waitingOnMe)
        }
    }

    /// The same two hook kinds from a Claude session never take Codex's handling, and change
    /// nothing: a Claude session's state follows its driver, and a Codex rollout is not a
    /// transcript it may report.
    @Test func lifecycleHooksFromClaudeOrUnknownSessionsNeverTakeTheCodexPath() async throws {
        try await withCodexHarness { h, log in
            try h.addSession(id: "s-1", status: .idle)
            _ = await h.engine.handleHook(h.event(.preToolUse, session: "s-1"))
            #expect(try h.session("s-1")?.status == .idle)
            _ = await h.engine.handleHook(h.event(.sessionStart, session: "s-1", payload: ["transcript_path": .string(rollout)]))
            _ = await h.engine.handleHook(h.event(.sessionStart, session: "ghost", payload: ["transcript_path": .string(rollout)]))
            _ = await h.engine.handleHook(h.event(.preToolUse, session: "ghost"))
            #expect(log.all.isEmpty)
            #expect(await h.engine.codexHooksSeen.isEmpty)
        }
    }

    // MARK: Needs the terminal, as clients see it

    @Test func clientsSeeACodexSessionNeedItsTerminalUntilItsFirstHook() async throws {
        try await withCodexHarness { h, _ in
            let recorder = await h.subscribe()
            _ = await h.startInTerminal(prompt: nil, mode: .rules, agent: .codex)
            let id = try #require(try h.store.sessions().first?.id)
            #expect(await recorder.waitFor { $0.contains { $0.updatedSession?.needsTerminal == true } })
            let fresh = await h.subscribe()
            #expect(await fresh.waitFor { events in
                events.contains { event in
                    if case .snapshot(let sessions, _, _, _) = event { return sessions.first?.needsTerminal == true }
                    return false
                }
            })

            _ = await h.engine.handleHook(h.event(.preToolUse, session: id))
            #expect(await recorder.waitFor { $0.last?.updatedSession.map { $0.needsTerminal == nil } == true })
            // Only the first hook announces the change.
            let announced = recorder.events.count
            _ = await h.engine.handleHook(h.event(.preToolUse, session: id))
            #expect(recorder.events.count == announced)

            #expect(await h.engine.handle(.retire(sessionId: id)).isEmpty)
            #expect(await h.engine.codexHooksSeen.isEmpty)
        }
    }

    @Test func aFirstHookThatCannotBeAnnouncedStillCounts() async throws {
        try await withCodexHarness { h, log in
            _ = await h.startInTerminal(prompt: nil, mode: .rules, agent: .codex)
            let id = try #require(try h.store.sessions().first?.id)
            try h.breakTable("events")
            _ = await h.engine.handleHook(h.event(.stop, session: id))
            #expect(log.all.contains { $0.hasPrefix("host: recording the first hook of session \(id) failed") })
            #expect(await h.engine.needsTerminal(sessionId: id) == false)
        }
    }

    /// `~/` in a reported rollout path is the home the host was given, never the process's own.
    @Test func aRolloutPathUnderTheHomeIsReadAgainstTheHostsHome() async throws {
        let log = LogLines()
        let h = try EngineHarness(log: { if !isFlowLog($0) { log.append($0) } }, codexPath: codex, home: "/h")
        defer { h.cleanup() }
        _ = await h.startInTerminal(agent: .codex)
        let id = try #require(try h.store.sessions().first?.id)
        _ = await h.engine.handleHook(h.event(.sessionStart, session: id, payload: ["transcript_path": "~/.codex/sessions/x.jsonl"]))
        // No timeline here: the expanded path goes no further, and is never logged.
        #expect(log.all == ["host: ignored a transcript path for session \(id)"])
    }

    /// Codex's dialogs are the user's: the host reads a Codex pane, at launch and later, to
    /// tell the user what it asks, and never presses a key in one.
    @Test func aCodexPaneIsReadButNeverTypedInto() async throws {
        let timing = DialogTiming(pollInterval: .milliseconds(1), launchPolls: 5, stallAfter: 10)
        let h = try EngineHarness(dialogTiming: timing, codexPath: codex)
        defer { h.cleanup() }
        _ = await h.startInTerminal(prompt: nil, mode: .rules, agent: .codex)
        #expect(await eventually { h.runner.calls.filter { $0.first == "capture-pane" }.count == timing.launchPolls })
        h.clock.advance(by: 60)
        await h.engine.checkStalledSessions()
        #expect(h.runner.calls.filter { $0.first == "capture-pane" }.count == timing.launchPolls + 1)
        #expect(!h.runner.calls.contains { $0.first == "send-keys" || $0.first == "paste-buffer" })
        #expect(await h.engine.needsTerminal.isEmpty)
    }

    /// A terminal session's permission hook gets no verdict: approvals go through the protocol.
    @Test func aCodexPermissionHookGetsNoVerdict() async throws {
        try await withCodexHarness { h, _ in
            _ = await h.startInTerminal(prompt: nil, mode: .rules, agent: .codex)
            let id = try #require(try h.store.sessions().first?.id)
            let envelope = HookEnvelope(
                kind: .permissionRequest, sessionId: id, requestId: UUID(),
                payload: ["hook_event_name": "PermissionRequest", "tool_name": "Bash", "tool_input": ["command": "ls"]])
            let reply = await h.engine.handleHook(envelope)
            #expect(reply.verdict == nil && reply.message == nil && reply.updatedInput == nil)
            #expect(reply.requestId == envelope.requestId)
            #expect(await h.engine.needsTerminal(sessionId: id) == false)
            #expect(try h.store.pendingDecisions().isEmpty)
        }
    }

    @Test func theStoreKeepsEachSessionsAgent() throws {
        let store = try Store(path: ":memory:")
        for agent in [AgentKind.claude, .codex] {
            try store.upsert(SessionInfo(
                id: agent.rawValue, name: "n", projectPath: "/p", status: .idle,
                lastActivity: Date(timeIntervalSince1970: 1), task: nil, agent: agent))
        }
        #expect(try store.sessions().map(\.agent) == [.claude, .codex])
        try store.rawDatabase.execute(
            "INSERT INTO sessions (id, name, project_path, status, last_activity, agent) VALUES ('x', 'n', '/p', 'idle', 1, 'gemini')")
        #expect(throws: StoreError.self) { try store.sessions() }
    }

}

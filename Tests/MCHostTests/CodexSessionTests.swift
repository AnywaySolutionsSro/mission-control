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

/// `startSession` picks the agent; Codex sessions run in tmux with `-c` hooks and the user
/// is needed in the terminal until their first hook arrives.
@Suite struct CodexSessionTests {
    @Test(arguments: [
        (PermissionMode.rules, "on-request"),
        (.acceptEdits, "on-request"),
        (.bypass, "never"),
    ])
    func aCodexSessionStartsCodexInTmux(_ mode: PermissionMode, _ policy: String) async throws {
        try await withCodexHarness { h, _ in
            let recorder = await h.subscribe()
            let replies = await h.engine.handle(
                .startSession(projectPath: h.projectPath, prompt: "fix the bug", permissionMode: mode, agent: .codex))
            #expect(replies.isEmpty)
            let session = try #require(try h.store.sessions().first)
            #expect(session.agent == .codex)
            #expect(session.permissionMode == mode)
            let call = try #require(h.runner.calls.first)
            let expected = try CodexCommand.arguments(
                codexPath: codex, hookBinary: h.hookBinary, projectPath: h.projectPath, mode: mode, prompt: "fix the bug",
                extra: LaunchFlags.codexNoUpdateCheck)
            #expect(Array(call.suffix(expected.count + 1)) == ["--"] + expected)
            // The flags come before the prompt, which stays the last argument after `--`.
            #expect(Array(expected.suffix(4)) == LaunchFlags.codexNoUpdateCheck + ["--", "fix the bug"])
            #expect(expected.contains(policy))
            #expect(call.contains("MC_SESSION_ID=\(session.id)"))
            #expect(call.contains("MC_HOOK_SOCKET=\(h.paths.hookSocket.path)"))
            // No settings file: Codex gets its hooks on the command line.
            #expect(try FileManager.default.contentsOfDirectory(atPath: h.paths.settingsDir.path).isEmpty)
            #expect(await recorder.waitFor { $0.contains { $0.updatedSession?.agent == .codex } })
        }
    }

    @Test(arguments: [AgentKind?.none, .claude])
    func noAgentOrClaudeStartsClaude(_ agent: AgentKind?) async throws {
        try await withCodexHarness { h, _ in
            #expect(await h.engine.handle(
                .startSession(projectPath: h.projectPath, prompt: nil, permissionMode: nil, agent: agent)).isEmpty)
            let session = try #require(try h.store.sessions().first)
            #expect(session.agent == .claude)
            #expect(h.runner.calls.first?.contains("/opt/claude/bin/claude") == true)
            #expect(await h.engine.needsTerminal(sessionId: session.id) == false)
        }
    }

    @Test func anUnknownAgentOrAMissingCodexIsRefused() async throws {
        try await withCodexHarness { h, _ in
            #expect(await h.engine.handle(
                .startSession(projectPath: h.projectPath, prompt: nil, agent: .unknown)) == [.error("unknown agent")])
        }
        try await withCodexHarness(codexPath: nil) { h, _ in
            #expect(await h.engine.handle(
                .startSession(projectPath: h.projectPath, prompt: nil, agent: .codex)) == [.error("codex not found")])
            let stored = try h.store.sessions()
            #expect(stored.isEmpty)
            #expect(h.runner.calls.isEmpty)
        }
    }

    @Test func aBadHookPathFailsTheStartWithoutASession() async throws {
        try await withCodexHarness { h, _ in
            let engine = HostEngine(
                store: h.store, rules: .init(), tmux: TmuxController(runner: h.runner, tmux: URL(fileURLWithPath: "/t")),
                notifier: nil, paths: h.paths, config: h.config, hookBinary: URL(fileURLWithPath: "/a\nb"),
                clock: { Date() })
            #expect(await engine.handle(
                .startSession(projectPath: h.projectPath, prompt: nil, agent: .codex)) == [.error("could not start session")])
            let stored = try h.store.sessions()
            #expect(stored.isEmpty)
        }
    }

    @Test func aCodexSessionNeedsTheTerminalUntilItsFirstHook() async throws {
        try await withCodexHarness { h, _ in
            _ = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, agent: .codex))
            let id = try #require(try h.store.sessions().first?.id)
            #expect(await h.engine.needsTerminal(sessionId: id))
            // Typing could answer a trust dialog: refused, and nothing reaches tmux.
            let before = h.runner.calls.count
            #expect(await h.engine.handle(.sendText(sessionId: id, text: "")) == [.error("session needs the terminal")])
            #expect(await h.engine.handle(.sendText(sessionId: id, text: "yes")) == [.error("session needs the terminal")])
            #expect(h.runner.calls.count == before)
            // Interrupt (Escape) stays available.
            #expect(await h.engine.handle(.interrupt(sessionId: id)).isEmpty)

            _ = await h.engine.handleHook(h.event(.stop, session: id))
            #expect(await h.engine.needsTerminal(sessionId: id) == false)
            #expect(await h.engine.handle(.sendText(sessionId: id, text: "go on")).isEmpty)
            #expect(await h.engine.needsTerminal(sessionId: "nope") == false)
        }
    }

    /// A path that passes the lexical check goes on to the timeline service, which has the
    /// last word (here there is none, so it is ignored and said so).
    @Test func sessionStartReportsAValidatedTranscript() async throws {
        try await withCodexHarness { h, log in
            _ = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, agent: .codex))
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
            #expect(try h.store.transcriptPath(sessionId: id) == nil)
        }
    }

    @Test func preToolUseMarksACodexSessionWorkingUnlessItWaitsOnTheUser() async throws {
        try await withCodexHarness { h, _ in
            _ = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, agent: .codex))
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

    /// The same two hook kinds from a Claude session take Claude's handling, never Codex's:
    /// a Codex rollout is not a transcript a Claude session may report.
    @Test func lifecycleHooksFromClaudeOrUnknownSessionsNeverTakeTheCodexPath() async throws {
        try await withCodexHarness { h, log in
            try h.addSession(id: "s-1", status: .idle)
            _ = await h.engine.handleHook(h.event(.preToolUse, session: "s-1"))
            #expect(try h.session("s-1")?.status == .working)
            _ = await h.engine.handleHook(h.event(.sessionStart, session: "s-1", payload: ["transcript_path": .string(rollout)]))
            #expect(log.all == ["host: session s-1 reported a transcript outside ~/.claude/projects; ignored"])
            _ = await h.engine.handleHook(h.event(.sessionStart, session: "ghost", payload: ["transcript_path": .string(rollout)]))
            _ = await h.engine.handleHook(h.event(.preToolUse, session: "ghost"))
            #expect(log.all.count == 1)
            #expect(await h.engine.codexHooksSeen.isEmpty)
        }
    }

    // MARK: Needs the terminal, as clients see it

    @Test func clientsSeeACodexSessionNeedItsTerminalUntilItsFirstHook() async throws {
        try await withCodexHarness { h, _ in
            let recorder = await h.subscribe()
            _ = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, agent: .codex))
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
            _ = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, agent: .codex))
            let id = try #require(try h.store.sessions().first?.id)
            try h.breakTable("events")
            _ = await h.engine.handleHook(h.event(.stop, session: id))
            #expect(log.all.contains { $0.hasPrefix("host: recording the first hook of session \(id) failed") })
            #expect(await h.engine.needsTerminal(sessionId: id) == false)
        }
    }

    /// A restarted host remembers which Codex sessions have reported a hook: it does not
    /// send the user back to the terminal or refuse their input. One that never did still
    /// needs it.
    @Test func aRestartedHostRemembersTheFirstHook() async throws {
        try await withCodexHarness { h, _ in
            _ = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, agent: .codex))
            _ = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, agent: .codex))
            let ids = try h.store.sessions().map(\.id)
            _ = await h.engine.handleHook(h.event(.stop, session: ids[0]))
            #expect(try h.store.sessionsWithHooksSeen() == [ids[0]])

            let restarted = HostEngine(
                store: h.store, rules: .init(), tmux: TmuxController(runner: h.runner, tmux: URL(fileURLWithPath: "/t")),
                notifier: nil, paths: h.paths, config: h.config, hookBinary: h.hookBinary, clock: { h.clock.now })
            try await restarted.restoreAgentState()
            #expect(await restarted.needsTerminal(sessionId: ids[0]) == false)
            #expect(await restarted.handle(.sendText(sessionId: ids[0], text: "go on")).isEmpty)
            #expect(await restarted.needsTerminal(sessionId: ids[1]))
            #expect(await restarted.handle(.sendText(sessionId: ids[1], text: "go on")) == [.error("session needs the terminal")])
            // The flags are the host's own: an update of the session leaves them alone.
            try h.store.upsert(try #require(try h.session(ids[0])).with(status: .idle, lastActivity: h.clock.now))
            #expect(try h.store.sessionsWithHooksSeen() == [ids[0]])
        }
    }

    /// Codex's dialogs are the user's: the host reads a Codex pane, at launch and later, to
    /// tell the user what it asks, and never presses a key in one.
    @Test func aCodexPaneIsReadButNeverTypedInto() async throws {
        let timing = DialogTiming(pollInterval: .milliseconds(1), launchPolls: 5, stallAfter: 10)
        let h = try EngineHarness(dialogTiming: timing, codexPath: codex)
        defer { h.cleanup() }
        _ = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, agent: .codex))
        #expect(await eventually { h.runner.calls.filter { $0.first == "capture-pane" }.count == timing.launchPolls })
        h.clock.advance(by: 60)
        await h.engine.checkStalledSessions()
        #expect(h.runner.calls.filter { $0.first == "capture-pane" }.count == timing.launchPolls + 1)
        #expect(!h.runner.calls.contains { $0.first == "send-keys" || $0.first == "paste-buffer" })
        #expect(await h.engine.needsTerminal.isEmpty)
    }

    @Test func onlyClaudeGetsClaudesEnvironment() async throws {
        #expect(HostEngine.agentEnvironment(.claude) == ClaudeCommand.environment)
        #expect(HostEngine.agentEnvironment(.codex(path: codex)).isEmpty)
        try await withCodexHarness { h, _ in
            _ = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, agent: .codex))
            let call = try #require(h.runner.calls.first)
            #expect(!call.contains { $0.hasPrefix("CLAUDE_CODE_") })
        }
    }

    /// Codex approvals use the same decision flow as Claude's.
    @Test func aCodexPermissionRequestGoesThroughTheRules() async throws {
        try await withCodexHarness { h, _ in
            _ = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, agent: .codex))
            let id = try #require(try h.store.sessions().first?.id)
            let recorder = await h.subscribe()
            let (task, record) = try await pendingRequest(h, recorder, envelope: h.permission(session: id))
            #expect(await h.engine.needsTerminal(sessionId: id) == false)
            #expect(await h.engine.handle(.decide(id: record.id, verdict: .deny, message: "no")).isEmpty)
            let reply = await task.value
            #expect(reply.verdict == .deny)
            #expect(reply.message == "no")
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

    /// A database from before the column keeps its sessions; they run Claude Code.
    @Test func migratingGivesOlderSessionsClaude() throws {
        let path = realTemporaryDirectory() + "/mc-migrate-agent-\(UUID().uuidString).sqlite"
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        }
        do {
            let raw = try Store(path: path).rawDatabase
            try raw.execute("DROP TABLE sessions")
            for statement in Migrations.all[0] where statement.contains("CREATE TABLE sessions") {
                try raw.execute(statement)
            }
            try raw.execute("ALTER TABLE sessions ADD COLUMN permission_mode TEXT NOT NULL DEFAULT 'rules'")
            try raw.execute(
                "INSERT INTO sessions (id, name, project_path, status, last_activity) VALUES ('old', 'n', '/p', 'idle', 1)")
            try raw.execute("PRAGMA user_version = 4")
        }
        let reopened = try Store(path: path)
        #expect(try reopened.sessions().first?.agent == .claude)
        #expect(try reopened.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [Int64(Migrations.all.count)])
    }
}

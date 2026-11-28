import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// tmux lists `live`, and `new-session` fails while `failStart` is set.
private final class RecoveryTmux: Sendable {
    private let state = Mutex<(live: [String], failStart: Bool)>(([], false))

    func set(live: [String]) { state.withLock { $0.live = live } }
    func failStarts() { state.withLock { $0.failStart = true } }

    var respond: @Sendable ([String]) -> ProcessResult {
        { [self] args in
            let (live, failStart) = state.withLock { ($0.live, $0.failStart) }
            switch args.first {
            case "list-sessions":
                return ProcessResult(status: 0, stdout: Data(live.map { $0 + "\n" }.joined().utf8), stderr: Data())
            case "new-session" where failStart:
                return ProcessResult(status: 1, stdout: Data(), stderr: Data("duplicate session".utf8))
            default:
                return ProcessResult(status: 0, stdout: Data(), stderr: Data())
            }
        }
    }
}

private final class Lines: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    var append: @Sendable (String) -> Void { { [self] line in lines.withLock { $0.append(line) } } }
}

private func name(_ id: String) -> String { SessionNaming.name(project: "demo", id: id) }

private let conversation = "0b0c1d2e-3f40-4152-8364-758697a8b9ca"

private func pendingDecision(session: String, at date: Date) -> DecisionRecord {
    DecisionRecord(
        id: UUID(), sessionId: session, requestId: "r-" + session, toolName: "Bash", headline: "h", detail: "d",
        status: .pending, decidedBy: nil, reason: nil, createdAt: date, decidedAt: nil)
}

@Suite struct SessionRecoveryStartTests {
    @Test func aRebootInterruptsWhatRanAndExpiresItsApprovals() async throws {
        let tmux = RecoveryTmux()
        let lines = Lines()
        let h = try EngineHarness(respond: tmux.respond, log: lines.append)
        defer { h.cleanup() }
        try h.addSession(id: "s-1", status: .working)
        try h.addSession(id: "s-2", status: .done)
        try h.addSession(id: "s-3", status: .interrupted)
        try h.store.insert(pendingDecision(session: "s-1", at: h.clock.now))
        h.clock.advance(by: HostEngine.sessionStartGrace)
        try await h.engine.start(after: .reboot)
        #expect(try h.session("s-1")?.status == .interrupted)
        #expect(try h.session("s-2") == nil)
        #expect(try h.session("s-3")?.status == .interrupted)
        let expired = try #require(try h.store.decision(requestId: "r-s-1"))
        #expect(expired.status == .expired)
        #expect(expired.reason == HostEngine.interruptedReason)
        #expect(lines.all.contains("host: session s-1 was interrupted (reboot); it can be resumed"))
        #expect(await h.engine.interruptedSessionIds() == ["s-1", "s-3"])
        // Maintenance leaves interrupted sessions alone.
        #expect(try await h.engine.reconcileSessions().isEmpty)
    }

    @Test func aHostCrashInterruptsOnlyWhenTmuxWentToo() async throws {
        let tmux = RecoveryTmux()
        let h = try EngineHarness(respond: tmux.respond)
        defer { h.cleanup() }
        try h.addSession(id: "s-1")
        try h.addSession(id: "s-2")
        h.clock.advance(by: HostEngine.sessionStartGrace)
        tmux.set(live: [name("s-2")])
        try await h.engine.start(after: .hostCrash)
        // tmux survived the crash, so s-1 ended on its own.
        #expect(try h.session("s-1") == nil)
        #expect(try h.session("s-2")?.status == .working)

        let other = try EngineHarness(respond: RecoveryTmux().respond)
        defer { other.cleanup() }
        try other.addSession(id: "s-1")
        try await other.engine.start(after: .hostCrash)
        #expect(try other.session("s-1")?.status == .interrupted)
    }

    @Test func aCleanRestartEndsMissingSessionsAfterTheirGrace() async throws {
        let h = try EngineHarness(respond: RecoveryTmux().respond)
        defer { h.cleanup() }
        try h.addSession(id: "s-1")
        h.clock.advance(by: HostEngine.sessionStartGrace)
        try h.addSession(id: "s-2")
        try await h.engine.start()
        #expect(try h.session("s-1") == nil)
        #expect(try h.session("s-2")?.status == .working)
    }

    @Test func aStoreThatCannotBeReadListsNothing() async throws {
        let lines = Lines()
        let h = try EngineHarness(log: lines.append)
        defer { h.cleanup() }
        try h.store.rawDatabase.execute("DROP TABLE sessions")
        #expect(await h.engine.interruptedSessionIds().isEmpty)
        #expect(lines.all.first?.hasPrefix("host: listing interrupted sessions failed") == true)
    }
}

@Suite struct SessionResumeTests {
    /// An interrupted session `s-1` with a recorded Claude conversation.
    func interrupted(_ h: EngineHarness, agent: AgentKind = .claude, mode: PermissionMode = .acceptEdits) throws {
        try h.store.upsert(SessionInfo(
            id: "s-1", name: name("s-1"), projectPath: h.projectPath, status: .interrupted,
            lastActivity: h.clock.now, task: "fix it", agent: agent, permissionMode: mode))
        try h.store.saveLaunch(LaunchRecord(
            sessionId: "s-1", agent: agent, conversationId: conversation, model: "opus", effort: "high",
            workingDirectory: h.projectPath))
    }

    @Test func resumesTheSameConversationWithTheSameSettings() async throws {
        let h = try EngineHarness(respond: RecoveryTmux().respond, sessionPath: { "/opt/homebrew/bin:/usr/bin" })
        defer { h.cleanup() }
        try interrupted(h)
        let recorder = await h.subscribe()
        #expect(await h.engine.handle(.resumeSession(sessionId: "s-1")).isEmpty)
        let settings = h.paths.settingsDir.appendingPathComponent("s-1.json")
        #expect(try Data(contentsOf: settings) == WorkerSettings.make(hookBinary: h.hookBinary))
        #expect(h.runner.calls == [[
            "new-session", "-d", "-s", name("s-1"), "-c", h.projectPath,
            // The plan tools again, as at the first start.
            "-e", "CLAUDE_CODE_ENABLE_TODO_TOOLS=1",
            "-e", "MC_HOOK_SOCKET=\(h.paths.hookSocket.path)", "-e", "MC_SESSION_ID=s-1",
            "-e", "PATH=" + SessionPath.cleaned("/opt/homebrew/bin:/usr/bin"),
            "--", "/usr/bin/env", "PATH=" + SessionPath.cleaned("/opt/homebrew/bin:/usr/bin"),
            "/opt/claude/bin/claude", "--resume", conversation, "--settings", settings.path,
            "--permission-mode", "acceptEdits", "--model", "opus", "--effort", "high",
        ]])
        #expect(try h.session("s-1")?.status == .working)
        #expect(await recorder.waitFor { $0.contains { $0.updatedSession?.status == .working } })
        // A second resume is refused: the session is no longer interrupted.
        #expect(await h.engine.resumeInterrupted("s-1") == [.error("session is not interrupted")])
    }

    @Test func anExistingSettingsFileIsKept() async throws {
        let h = try EngineHarness(respond: RecoveryTmux().respond)
        defer { h.cleanup() }
        try interrupted(h, mode: .rules)
        _ = try h.paths.writeSettings(Data("{}".utf8), sessionId: "s-1")
        #expect(await h.engine.resumeInterrupted("s-1").isEmpty)
        #expect(try Data(contentsOf: h.paths.settingsDir.appendingPathComponent("s-1.json")) == Data("{}".utf8))
        #expect(h.runner.calls.first?.contains("--resume") == true)
    }

    @Test func aCodexSessionResumesItsThreadWithItsOwnCommandLine() async throws {
        let h = try EngineHarness(respond: RecoveryTmux().respond, codexPath: "/opt/codex/bin/codex")
        defer { h.cleanup() }
        try interrupted(h, agent: .codex, mode: .rules)
        #expect(await h.engine.resumeInterrupted("s-1").isEmpty)
        let call = try #require(h.runner.calls.first)
        let command = Array(call.drop { $0 != "--" }.dropFirst())
        #expect(Array(command.prefix(5)) == ["/opt/codex/bin/codex", "resume", conversation, "--cd", h.projectPath])
        for override in try CodexCommand.hookOverrides(hookBinary: h.hookBinary) {
            #expect(command.contains(override))
        }
        #expect(Array(command.suffix(6)) == [
            "-m", "opus", "-c", "model_reasoning_effort=\"high\"", "-c", "check_for_update_on_startup=false",
        ])
        // Codex reads no settings file and no Claude variable, and nobody answers its dialogs.
        #expect(!call.contains("CLAUDE_CODE_ENABLE_TODO_TOOLS=1"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: h.paths.settingsDir.path).isEmpty)
        #expect(h.runner.calls.count == 1)
    }

    @Test func aCodexSessionCannotResumeWithoutCodex() async throws {
        let h = try EngineHarness(respond: RecoveryTmux().respond)
        defer { h.cleanup() }
        try interrupted(h, agent: .codex)
        #expect(await h.engine.resumeInterrupted("s-1") == [.error("the session’s agent is not installed")])
        #expect(try h.session("s-1")?.status == .interrupted)
    }

    @Test func unknownLiveOrUnresumableSessionsAreRefused() async throws {
        let h = try EngineHarness(respond: RecoveryTmux().respond)
        defer { h.cleanup() }
        #expect(await h.engine.resumeInterrupted("nope") == [.error("unknown session")])
        try h.addSession(id: "s-2", status: .working)
        #expect(await h.engine.resumeInterrupted("s-2") == [.error("session is not interrupted")])
        // No launch record and no conversation learnt from a hook.
        try h.addSession(id: "s-3", status: .interrupted)
        #expect(await h.engine.resumeInterrupted("s-3") == [.error("no conversation to resume")])
        #expect(try h.session("s-3")?.status == .interrupted)
        #expect(h.runner.calls.isEmpty)
    }

    @Test func aSessionIdThatCannotNameAFileFails() async throws {
        let lines = Lines()
        let h = try EngineHarness(respond: RecoveryTmux().respond, log: lines.append)
        defer { h.cleanup() }
        try h.store.upsert(SessionInfo(
            id: "bad id", name: "demo-bad", projectPath: h.projectPath, status: .interrupted,
            lastActivity: h.clock.now, task: nil))
        try h.store.saveLaunch(LaunchRecord(
            sessionId: "bad id", agent: .claude, conversationId: conversation, workingDirectory: h.projectPath))
        #expect(await h.engine.resumeInterrupted("bad id") == [.error("could not resume session")])
        #expect(lines.all.first?.hasPrefix("host: preparing to resume session bad id failed") == true)
    }

    @Test func aTmuxFailureInterruptsItAgain() async throws {
        let tmux = RecoveryTmux()
        tmux.failStarts()
        let h = try EngineHarness(respond: tmux.respond)
        defer { h.cleanup() }
        try interrupted(h)
        #expect(await h.engine.resumeInterrupted("s-1") == [.error("could not resume session")])
        #expect(try h.session("s-1")?.status == .interrupted)
    }

    @Test func autoResumeResumesEachAndCountsTheSuccesses() async throws {
        let h = try EngineHarness(respond: RecoveryTmux().respond)
        defer { h.cleanup() }
        try interrupted(h)
        try h.addSession(id: "s-2", status: .interrupted)
        let lines = Lines()
        #expect(await SessionRecovery.resumeAll(using: h.engine, log: lines.append) == 1)
        #expect(lines.all == [#"host: auto-resume of session s-2 failed: [MCProtocol.ServerMessage.error("no conversation to resume")]"#])
    }
}

@Suite struct ConversationBindingTests {
    @Test func startingASessionRecordsItsLaunch() async throws {
        try await withHarness { h in
            #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil)).isEmpty)
            let session = try #require(try h.store.sessions().first)
            #expect(try h.store.launchRecord(sessionId: session.id) == LaunchRecord(
                sessionId: session.id, agent: .claude, conversationId: session.id, workingDirectory: h.projectPath))
        }
    }

    @Test func hooksRebindTheConversation() async throws {
        try await withHarness { h in
            try h.addSession(id: "s-1")
            _ = await h.engine.handleHook(h.event(.stop, payload: ["session_id": .string(conversation)]))
            #expect(try h.store.launchRecord(sessionId: "s-1")?.conversationId == conversation)
            #expect(try h.store.launchRecord(sessionId: "s-1")?.agent == .claude)
            // The same id again changes nothing; a new one replaces it.
            _ = await h.engine.handleHook(h.event(.stop, payload: ["session_id": .string(conversation)]))
            _ = await h.engine.handleHook(h.event(.stop, payload: ["session_id": .string("c-2")]))
            #expect(try h.store.launchRecord(sessionId: "s-1")?.conversationId == "c-2")
            // Unsafe ids, missing ids and unknown sessions are ignored.
            _ = await h.engine.handleHook(h.event(.stop, payload: ["session_id": .string("--x")]))
            _ = await h.engine.handleHook(h.event(.stop))
            _ = await h.engine.handleHook(h.event(.stop, session: "nope", payload: ["session_id": .string("c-3")]))
            #expect(try h.store.launchRecord(sessionId: "s-1")?.conversationId == "c-2")
            #expect(try h.store.launchRecord(sessionId: "nope") == nil)
        }
    }

    @Test func aStoreFailureIsOnlyLogged() async throws {
        let lines = Lines()
        let h = try EngineHarness(log: lines.append)
        defer { h.cleanup() }
        try h.addSession(id: "s-1")
        try h.breakTable("session_launch")
        _ = await h.engine.handleHook(h.event(.stop, payload: ["session_id": .string(conversation)]))
        #expect(lines.all.contains { $0.hasPrefix("host: recording the conversation of session s-1 failed") })
    }
}

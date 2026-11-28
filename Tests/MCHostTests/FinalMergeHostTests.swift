import Foundation
import MCProtocol
import Testing
@testable import MCHost

private let codex = "/opt/codex/bin/codex"
private let thread = "0199c0de-0000-7000-8000-00000000abcd"

/// What joining the session view, the lifecycle host and crash recovery wired together:
/// Codex sessions start with the launch flags and tell the host their thread, Claude tells
/// it its conversation, and the supervisor reads recent conversation through the timeline.
@Suite struct FinalMergeHostTests {
    // MARK: Conversations

    @Test func aCodexSessionStartIsRecordedAndItsThreadComesFromSessionStart() async throws {
        let h = try EngineHarness(codexPath: codex)
        defer { h.cleanup() }
        #expect(await h.engine.handle(
            .startSession(projectPath: h.projectPath, prompt: "fix the bug", agent: .codex)).isEmpty)
        let session = try #require(try h.store.sessions().first)
        // No thread yet: Codex names its own, and nothing looked at its dialogs.
        #expect(try h.store.launchRecord(sessionId: session.id) == LaunchRecord(
            sessionId: session.id, agent: .codex, conversationId: nil, workingDirectory: h.projectPath))
        #expect(!h.runner.calls.contains { $0.first == "capture-pane" })

        _ = await h.engine.handleHook(h.event(.sessionStart, session: session.id, payload: [
            "session_id": .string(thread.uppercased()), "transcript_path": .string("/nowhere/rollout.jsonl"),
        ]))
        #expect(try h.store.launch(sessionId: session.id)?.conversationId == thread)
        // And a resume after a reboot continues that thread with the session's own flags.
        let record = try #require(try h.store.launchRecord(sessionId: session.id))
        let resume = try ResumeCommand.arguments(
            for: record, mode: .rules,
            tools: .init(claudePath: "/c/claude", codexPath: codex, hookBinary: h.hookBinary),
            settings: { throw HostPathsError.invalidSessionId })
        #expect(Array(resume.prefix(5)) == [codex, "resume", thread, "--cd", h.projectPath])
    }

    @Test func aHookThatArrivesBeforeTheLaunchIsRecordedKeepsItsThread() async throws {
        let h = try EngineHarness(codexPath: codex)
        defer { h.cleanup() }
        let session = SessionInfo(
            id: "cx-1", name: "mc-demo-cx-1", projectPath: h.projectPath, status: .working, lastActivity: h.clock.now,
            task: nil, agent: .codex)
        try h.store.upsert(session)
        await h.engine.noteConversation(of: session.id, conversationId: thread)
        await h.engine.recordLaunch(of: session, conversationId: nil, choice: LaunchChoice(model: "gpt-5.5"))
        #expect(try h.store.launch(sessionId: session.id) == SessionLaunch(
            sessionId: session.id, conversationId: thread, model: "gpt-5.5"))
    }

    @Test func claudeReportsItsConversationFromSessionStart() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        try h.addSession()
        // After `/clear` Claude runs another conversation in the same session.
        _ = await h.engine.handleHook(h.event(.sessionStart, payload: ["session_id": .string(thread), "source": .string("clear")]))
        #expect(try h.store.launch(sessionId: "s-1")?.conversationId == thread)
        // Not an id an agent writes: ignored.
        _ = await h.engine.handleHook(h.event(.sessionStart, payload: ["session_id": .string("--resume")]))
        #expect(try h.store.launch(sessionId: "s-1")?.conversationId == thread)
    }

    @Test func theAppsLifecycleStartsCodexWithItsSessionCommandLine() throws {
        let request = CodexLaunchRequest(
            codexPath: codex, hookBinary: URL(fileURLWithPath: "/h/mc-hook"), projectPath: "/p", mode: .bypass)
        let expected = try CodexCommand.arguments(
            codexPath: codex, hookBinary: request.hookBinary, projectPath: "/p", mode: .bypass, prompt: nil)
        #expect(try AgentLifecycle.codexLaunch(request) == expected)
        #expect(LaunchFlags.codexResume(launch: expected, threadId: thread, choice: LaunchChoice()).prefix(3)
            == [codex, "resume", thread])
    }

    // MARK: Supervisor excerpts

    @Test func theSupervisorReadsRecentMessagesOfTheProjectsSessions() async throws {
        let dir = try TranscriptDir()
        let h = try EngineHarness(timeline: manualService(dir))
        defer {
            h.cleanup()
            dir.cleanup()
        }
        try h.addSession()
        try dir.append("a hello\nb PLAN\nc world\n")
        // Only messages, oldest first; the plan is left out.
        #expect(await h.engine.timelineExcerpts(projectPath: h.projectPath) == ["User: hello#1", "User: world#3"])
        #expect(await h.engine.timelineExcerpts(projectPath: "/elsewhere").isEmpty)

        let lines = (0..<10).map { "m\($0) text\n" }.joined()
        try dir.append(lines)
        let recent = await h.engine.timelineExcerpts(projectPath: h.projectPath)
        #expect(recent.count == HostEngine.excerptsPerSession)
        #expect(recent.last == "User: text#13")

        // A second session of the project: the most recently active one comes first.
        h.clock.advance(by: 60)
        try h.addSession(id: "s-2")
        let both = await h.engine.timelineExcerpts(projectPath: h.projectPath)
        #expect(both.count == 2 * HostEngine.excerptsPerSession)
        // No supervisor on this engine: it is shown nothing.
        #expect(await h.engine.supervisorExcerpts(projectPath: h.projectPath).isEmpty)
    }

    @Test func withoutATimelineTheSupervisorReadsNothing() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        try h.addSession()
        #expect(await h.engine.timelineExcerpts(projectPath: h.projectPath).isEmpty)
    }

    @Test func excerptsNameWhoSpoke() {
        func item(_ kind: TimelineItem.Kind) -> TimelineItem { TimelineItem(id: "i", at: Date(), kind: kind) }
        #expect(TimelineService.excerpt(item(.userMessage(text: "do it"))) == "User: do it")
        #expect(TimelineService.excerpt(item(.assistantText(text: "done"))) == "Agent: done")
        let call = ToolCall(toolUseId: "t", name: "Bash", summary: "cat .env", status: .succeeded)
        #expect(TimelineService.excerpt(item(.toolCall(call))) == nil)
        #expect(TimelineService.excerpt(item(.unknown)) == nil)
    }
}

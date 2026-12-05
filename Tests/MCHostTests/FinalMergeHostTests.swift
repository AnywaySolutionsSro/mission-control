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
    // MARK: Supervisor excerpts

    @Test func theSupervisorReadsRecentMessagesOfTheProjectsSessions() async throws {
        let service = manualService()
        let dir = TimelineFeed(service)
        let h = try EngineHarness(timeline: service)
        defer { h.cleanup() }
        try h.addSession()
        await dir.append("a hello\nb PLAN\nc world\n")
        // Only messages, oldest first; the plan is left out.
        #expect(await h.engine.timelineExcerpts(projectPath: h.projectPath) == ["User: hello#1", "User: world#3"])
        #expect(await h.engine.timelineExcerpts(projectPath: "/elsewhere").isEmpty)

        let lines = (0..<10).map { "m\($0) text\n" }.joined()
        await dir.append(lines)
        let recent = await h.engine.timelineExcerpts(projectPath: h.projectPath)
        #expect(recent.count == HostEngine.excerptsPerSession)
        #expect(recent.last == "User: text#13")

        // A second session of the project: the most recently active one comes first.
        h.clock.advance(by: 60)
        try h.addSession(id: "s-2")
        await TimelineFeed(service, sessionId: "s-2").append(lines)
        let both = await h.engine.timelineExcerpts(projectPath: h.projectPath)
        #expect(both.count == 2 * HostEngine.excerptsPerSession)
        // Once the gatherer has what it keeps, older sessions are not read.
        for id in ["s-3", "s-4", "s-5"] {
            h.clock.advance(by: -1)
            try h.addSession(id: id)
            await TimelineFeed(service, sessionId: id).append(lines)
        }
        let capped = await h.engine.timelineExcerpts(projectPath: h.projectPath)
        #expect(ProjectContext.maxExcerpts == 20)
        #expect(capped.count == 4 * HostEngine.excerptsPerSession)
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

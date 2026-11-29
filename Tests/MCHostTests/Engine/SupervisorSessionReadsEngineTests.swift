import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// What the engine answers the supervisor's live session reads: only what it already holds
/// (the store, the catalog cache, the timeline it was fed, the lifecycle flags). A read never
/// starts, resumes or messages an agent.
@Suite struct SupervisorSessionReadsEngineTests {
    private func cold(_ h: EngineHarness, id: String = "cold-1") throws -> String {
        let session = SessionInfo(
            id: id, name: "demo-" + id, projectPath: h.projectPath, status: .idle, lastActivity: h.clock.now, task: nil,
            agent: .claude, model: "sonnet", contextUsedPercent: 12, costUSD: 0.5, drive: .structured)
        try h.store.upsert(session)
        return id
    }

    private func call(_ id: String, at seconds: TimeInterval, _ name: String = "Bash", summary: String) -> TimelineItem {
        TimelineItem(
            id: id, at: Date(timeIntervalSince1970: 1_800_000_000 + seconds),
            kind: .toolCall(ToolCall(toolUseId: id, name: name, summary: summary, status: .succeeded)))
    }

    @Test(.timeLimit(.minutes(1))) func readingStateNeverSpawnsOrMessagesAnAgent() async throws {
        let h = try await EngineHarness(scripts: [:])
        defer { h.cleanup() }
        let cold = try cold(h)
        let state = try #require(await h.engine.supervisorSessionState(sessionId: cold))
        #expect(state.session.id == cold && state.session.drive == .structured && state.session.model == "sonnet")
        #expect(state.mcp.isEmpty && state.models.isEmpty && state.pendingApprovals == 0 && !state.needsLogin && state.effort == nil)
        // A cold session's conversation is not read from disk for it: nothing was fed yet.
        #expect(await h.engine.supervisorSessionActivity(sessionId: cold, limit: 40).isEmpty)
        #expect(h.recorder.specs.isEmpty)
        #expect(h.transport == nil)
        #expect(h.transport?.written.isEmpty ?? true)
        #expect(await h.status(cold) == .idle)
    }

    @Test(.timeLimit(.minutes(1))) func aLiveSessionsStateIsWhatTheEngineHolds() async throws {
        let agent = ComposeAgent()
        let models = [AgentModelOption(id: "opus", label: "Opus", efforts: ["high"], defaultEffort: "high")]
        let servers = [McpServerInfo(name: "github", state: .needsAuth, toolCount: nil)]
        agent.greeting = [
            .catalog(SessionCatalog(sessionId: "x", commands: [], agents: [], models: models, modes: [.rules], mcp: [])),
            .mcp(servers),
        ]
        let (h, _) = try await composeHarness([agent])
        defer { h.cleanup() }
        let id = try await h.start()
        #expect(await eventually { await h.engine.supervisorSessionState(sessionId: id)?.mcp == servers })
        _ = try h.pendingDecision(for: id)
        _ = try h.pendingDecision(for: "someone-else")
        var launch = SessionLaunch(sessionId: id)
        launch.effort = "high"
        try h.store.saveLaunch(launch)
        await h.engine.flagSignIn(of: .claude)
        let before = agent.calls
        let specs = h.recorder.specs.count
        let state = try #require(await h.engine.supervisorSessionState(sessionId: id))
        #expect(state.models == ["opus"] && state.mcp == servers && state.pendingApprovals == 1)
        #expect(state.needsLogin && state.effort == "high")
        #expect(SessionReadTools.describe(state).contains("pending approvals: 1"))
        // Its activity is the fed timeline's tool calls and notices, newest last.
        await h.timeline?.ingest(sessionId: id, items: [
            call("c1", at: 1, summary: "npm test"),
            TimelineItem(id: "m1", at: Date(timeIntervalSince1970: 1_800_000_002), kind: .assistantText(text: "done")),
            call("c2", at: 3, summary: "git status"), call("c3", at: 4, summary: "ls"),
        ], reset: false)
        let activity = await h.engine.supervisorSessionActivity(sessionId: id, limit: 2)
        #expect(activity.map(\.id) == ["c2", "c3"])
        #expect(await h.engine.supervisorSessionActivity(sessionId: id, limit: 400).map(\.id) == ["c1", "c2", "c3"])
        #expect(await h.engine.supervisorSessionActivity(sessionId: id, limit: 0).isEmpty)
        // Nothing reached the agent.
        let after = agent.calls
        #expect(after.inputs.count == before.inputs.count && after.interrupts == before.interrupts)
        #expect(after.applied.count == before.applied.count && after.performed.count == before.performed.count)
        #expect(after.starts == before.starts && after.stops == before.stops)
        #expect(after.searches == before.searches && after.cancels == before.cancels)
        #expect(h.recorder.specs.count == specs)
        await h.engine.stopAgent(of: id)
    }

    @Test(.timeLimit(.minutes(1))) func anUnknownSessionReadsAsNothing() async throws {
        let h = try await EngineHarness(scripts: [:])
        defer { h.cleanup() }
        #expect(await h.engine.supervisorSessionState(sessionId: "nope") == nil)
        #expect(await h.engine.supervisorSessionActivity(sessionId: "nope", limit: 10).isEmpty)
        #expect(h.recorder.specs.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func theAppAccessReadsThroughTheEngineAndNothingWithoutOne() async throws {
        let h = try await EngineHarness(scripts: [:])
        defer { h.cleanup() }
        let cold = try cold(h)
        let engine = h.engine
        let access = SupervisorAppAccess.reading { engine }
        #expect(await access.sessionState(cold)?.session.id == cold)
        #expect(await access.sessionActivity(cold, 10).isEmpty)
        let gone = SupervisorAppAccess.reading { nil }
        #expect(await gone.sessionState(cold) == nil)
        #expect(await gone.sessionActivity(cold, 10).isEmpty)
        #expect(h.recorder.specs.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aStoreThatCannotBeReadReadsAsNothing() async throws {
        let h = try await EngineHarness(scripts: [:])
        defer { h.cleanup() }
        let cold = try cold(h)
        await h.timeline?.ingest(sessionId: cold, items: [call("c1", at: 1, summary: "ls")], reset: false)
        // Without the decisions table the session reads with none pending.
        try h.store.rawDatabase.execute("DROP TABLE decisions")
        #expect(await h.engine.supervisorSessionState(sessionId: cold)?.pendingApprovals == 0)
        // Without the sessions table the session is unknown, and so is its activity.
        #expect(await h.engine.supervisorSessionActivity(sessionId: cold, limit: 10).map(\.id) == ["c1"])
        try h.store.rawDatabase.execute("DROP TABLE sessions")
        #expect(await h.engine.supervisorSessionState(sessionId: cold) == nil)
        #expect(await h.engine.supervisorSessionActivity(sessionId: cold, limit: 10).isEmpty)
        #expect(h.recorder.specs.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func withoutATimelineThereIsNoActivity() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        let cold = try cold(h)
        #expect(await h.engine.supervisorSessionActivity(sessionId: cold, limit: 10).isEmpty)
    }
}

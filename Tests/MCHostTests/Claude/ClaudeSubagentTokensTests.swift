import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// U12: a Claude subagent's tokens (`task_progress`, the Agent call's
/// `tool_use_result.totalTokens`), and a background task's host start time and launching call
/// (`task_started`). The fixture `claude/lines-subagents.jsonl` is constructed, not recorded.
struct ClaudeSubagentTokensTests {
    typealias H = MapperHarness
    let t0 = H.t0
    static let foreground = "toolu_000000000000000000000041"
    static let background = "toolu_000000000000000000000047"
    static let agentTask = "b0000000000000047"

    /// Each fixture line mapped one second after the one before.
    private func mapFixture() throws -> [[AgentEvent]] {
        var mapper = H.mapper()
        return try ClaudeFixtures.lines("claude/lines-subagents").enumerated().map { index, line in
            mapper.map(try #require(ClaudeInbound.decode(line)), at: t0 + TimeInterval(index))
        }
    }

    @Test func aForegroundSubagentsCallCarriesItsTokensAsTheyGrow() throws {
        let events = try mapFixture()
        let calls = H.toolCalls(events.prefix(6).flatMap { $0 })
        #expect(calls.allSatisfy { $0.toolUseId == Self.foreground })
        #expect(calls.map(\.status) == [.running, .running, .running, .succeeded])
        // Progress, then the result's own total.
        #expect(calls.map(\.tokens) == [nil, 1_200, 5_400, 6_021])
        // The task's start and end say nothing of their own.
        #expect(events[1].isEmpty && events[5].isEmpty)
        // Every update keeps the call's start.
        #expect(H.items(events.prefix(6).flatMap { $0 }).allSatisfy { $0.at == t0 })
    }

    @Test func aBackgroundAgentCarriesItsHostStartItsCallAndItsTokens() throws {
        let events = try mapFixture()
        let launched = H.toolCalls(events[8]).first
        #expect(launched?.status == .succeeded && launched?.tokens == nil)
        let listed = BackgroundTaskInfo(
            id: Self.agentTask, kind: .agent, summary: "Watch CI", startedAt: t0 + 7, toolUseId: Self.background)
        #expect(events[9] == [.background([listed])])
        #expect(events[10] == [.background([listed.with(tokens: 800)])])
        #expect(events[11] == [.background([])])
    }

    @Test func aTaskListedBeforeItsStartIsDatedWhenFirstListedAndKeepsThatDate() {
        var mapper = H.mapper()
        let list = #""tasks":[{"task_id":"bk1","task_type":"local_bash","tool_use_id":"toolu_9"}]"#
        let first = BackgroundTaskInfo(id: "bk1", kind: .shell, summary: "", startedAt: t0, toolUseId: "toolu_9")
        #expect(mapper.map(H.system("background_tasks_changed", list), at: t0) == [.background([first])])
        // A later start or listing does not move the date; the start fills in nothing new.
        #expect(mapper.map(H.system("task_started", #""task_id":"bk1","tool_use_id":"toolu_8""#), at: t0 + 5).isEmpty)
        #expect(mapper.map(H.system("background_tasks_changed", list), at: t0 + 9) == [.background([first])])
    }

    @Test func progressThatSaysNothingNewOrNothingReadableAddsNothing() {
        var mapper = H.mapper()
        _ = mapper.map(H.toolUse("toolu_5", name: "Agent", input: #"{"description":"d","prompt":"p"}"#), at: t0)
        let progress = { (tokens: String) in
            H.system("task_progress", #""task_id":"ag1","tool_use_id":"toolu_5","usage":{"total_tokens":\#(tokens)}"#)
        }
        #expect(H.toolCalls(mapper.map(progress("10"), at: t0)).map(\.tokens) == [10])
        #expect(mapper.map(progress("10"), at: t0).isEmpty)
        for hostile in ["-1", "1.5", "1e300", #""many""#, "null"] {
            #expect(mapper.map(progress(hostile), at: t0).isEmpty)
        }
        #expect(mapper.map(H.system("task_progress", #""tool_use_id":"toolu_5","usage":{"total_tokens":20}"#), at: t0).isEmpty)
        #expect(mapper.map(H.system("task_progress", #""task_id":"bad id","usage":{"total_tokens":20}"#), at: t0).isEmpty)
        // A task whose call is unknown, and one without a call, update nothing.
        #expect(mapper.map(H.system("task_progress", #""task_id":"ag2","tool_use_id":"toolu_6","usage":{"total_tokens":20}"#), at: t0).isEmpty)
        #expect(mapper.map(H.system("task_progress", #""task_id":"ag3","usage":{"total_tokens":20}"#), at: t0).isEmpty)
        // The result without a total keeps the last progress.
        let done = H.toolCalls(mapper.map(H.toolResult("toolu_5", content: #""ok""#, structured: #"{"status":"completed"}"#), at: t0))
        #expect(done.map(\.tokens) == [10])
    }

    @Test func progressFindsItsCallThroughTheTaskStart() {
        var mapper = H.mapper()
        _ = mapper.map(H.toolUse("toolu_5", name: "Task", input: #"{"description":"d","prompt":"p"}"#), at: t0)
        _ = mapper.map(H.system("task_started", #""task_id":"ag1","tool_use_id":"toolu_5","task_type":"local_agent""#), at: t0)
        let update = mapper.map(H.system("task_progress", #""task_id":"ag1","usage":{"total_tokens":33}"#), at: t0)
        #expect(H.toolCalls(update).map(\.tokens) == [33])
    }

    @Test func onlyASubagentsCallGetsTokens() {
        var mapper = H.mapper()
        _ = mapper.map(H.toolUse("toolu_5"), at: t0)
        #expect(mapper.map(H.system("task_progress", #""task_id":"x1","tool_use_id":"toolu_5","usage":{"total_tokens":5}"#), at: t0).isEmpty)
        let done = H.toolCalls(mapper.map(H.toolResult("toolu_5", structured: #"{"totalTokens":99}"#), at: t0))
        #expect(done.map(\.tokens) == [nil])
    }

    @Test func aHostileTotalIsNoTotal() {
        var mapper = H.mapper()
        for (index, total) in ["-5", "2.5", "1e300", #""lots""#, "true"].enumerated() {
            let id = "toolu_\(index)"
            _ = mapper.map(H.toolUse(id, name: "Agent", input: #"{"description":"d"}"#), at: t0)
            let done = H.toolCalls(mapper.map(H.toolResult(id, structured: #"{"totalTokens":\#(total)}"#), at: t0))
            #expect(done.map(\.tokens) == [nil])
        }
    }

    @Test func theTasksRememberedAreBounded() {
        var mapper = H.mapper()
        for index in 0..<(ClaudeEventMapper.maxTrackedTasks + 5) {
            _ = mapper.map(H.system("task_started", #""task_id":"t\#(index)","tool_use_id":"toolu_\#(index)""#), at: t0)
        }
        #expect(mapper.trackedTasks == ClaudeEventMapper.maxTrackedTasks)
    }
}

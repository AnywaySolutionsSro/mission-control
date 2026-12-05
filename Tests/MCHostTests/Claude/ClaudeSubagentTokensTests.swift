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
        _ = mapper.map(H.system("task_started", #""task_id":"ag1""#), at: t0)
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
        // A task never started nor listed is not counted (nor remembered); a started one whose
        // call is unknown updates nothing.
        #expect(mapper.trackedTasks == 1)
        #expect(mapper.map(H.system("task_progress", #""task_id":"ag2","tool_use_id":"toolu_6","usage":{"total_tokens":20}"#), at: t0).isEmpty)
        #expect(mapper.map(H.system("task_progress", #""task_id":"ag3","usage":{"total_tokens":20}"#), at: t0).isEmpty)
        #expect(mapper.trackedTasks == 1)
        _ = mapper.map(H.system("task_started", #""task_id":"ag4","tool_use_id":"toolu_6""#), at: t0)
        #expect(mapper.map(H.system("task_progress", #""task_id":"ag4","usage":{"total_tokens":20}"#), at: t0).isEmpty)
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
        _ = mapper.map(H.system("task_started", #""task_id":"x1""#), at: t0)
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

    /// Review: a burst of progress sends the background list far fewer times than it has
    /// lines; the last count still goes out after the interval, and a status change at once.
    @Test func aBurstOfProgressIsCoalesced() {
        var mapper = H.mapper()
        _ = mapper.map(H.system("background_tasks_changed", #""tasks":[{"task_id":"ag1","task_type":"local_agent"}]"#), at: t0)
        let lines = 100
        var lists: [[BackgroundTaskInfo]] = []
        for index in 0..<lines {
            let progress = H.system("task_progress", #""task_id":"ag1","usage":{"total_tokens":\#(index + 1)}"#)
            for case .background(let list) in mapper.map(progress, at: t0 + TimeInterval(index) * 0.1) { lists.append(list) }
        }
        // 10 s of lines, one report per 1.5 s at most.
        #expect(lists.count <= 8 && lists.count >= 6)
        #expect(lists.first?.first?.tokens == 1)
        // A quiet moment, then any line past the interval carries the held count.
        let later = mapper.map(H.system("status", #""status":"requesting""#), at: t0 + 30)
        #expect(later == [.background([BackgroundTaskInfo(id: "ag1", kind: .agent, summary: "", startedAt: t0, tokens: 100)])])
        #expect(mapper.map(H.system("status", #""status":"requesting""#), at: t0 + 40).isEmpty)
        // A held count rides on the next list a status change sends, and is then not sent again.
        _ = mapper.map(H.system("task_progress", #""task_id":"ag1","usage":{"total_tokens":200}"#), at: t0 + 30.5)
        let ended = mapper.map(H.system("task_notification", #""task_id":"ag1""#), at: t0 + 30.6)
        #expect(ended == [.background([])])
        #expect(mapper.map(H.system("status", #""status":"requesting""#), at: t0 + 60).isEmpty)
    }

    @Test func theTasksRememberedAreBounded() {
        var mapper = H.mapper()
        for index in 0..<(ClaudeEventMapper.maxTrackedTasks + 5) {
            _ = mapper.map(H.system("task_started", #""task_id":"t\#(index)","tool_use_id":"toolu_\#(index)""#), at: t0)
        }
        #expect(mapper.trackedTasks == ClaudeEventMapper.maxTrackedTasks)
    }

    @Test func aStartWithoutATaskIdIsNotRemembered() {
        var mapper = H.mapper()
        #expect(mapper.map(H.system("task_started", #""tool_use_id":"toolu_1""#), at: t0).isEmpty)
        #expect(mapper.map(H.system("task_started", #""task_id":"","tool_use_id":"toolu_1""#), at: t0).isEmpty)
        #expect(mapper.trackedTasks == 0)
    }

    @Test func aHeldCountGoesOutAfterTheLinesOwnEvents() {
        var mapper = H.mapper()
        _ = mapper.map(H.system("background_tasks_changed", #""tasks":[{"task_id":"ag1","task_type":"local_agent"}]"#), at: t0)
        let progress = { (tokens: Int) in H.system("task_progress", #""task_id":"ag1","usage":{"total_tokens":\#(tokens)}"#) }
        #expect(mapper.map(progress(1), at: t0).count == 1)
        // Within the interval: held.
        #expect(mapper.map(progress(2), at: t0 + 0.1).isEmpty)
        // A line with events of its own, past the interval: they go first, then the held list.
        let later = mapper.map(H.toolUse("toolu_7"), at: t0 + 30)
        #expect(later.count == 2)
        #expect(H.toolCalls(Array(later.prefix(1))).map(\.toolUseId) == ["toolu_7"])
        #expect(later.last == .background([BackgroundTaskInfo(id: "ag1", kind: .agent, summary: "", startedAt: t0, tokens: 2)]))
    }
}

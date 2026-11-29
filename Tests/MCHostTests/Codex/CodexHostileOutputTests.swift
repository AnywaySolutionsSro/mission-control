import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X2, review focus 3: hostile CLI output. An item id reused with another type, ids that
/// are not ids, ANSI and RTL text in every string, huge strings, and floods of new ids.
struct CodexHostileOutputTests {
    typealias M = CodexMapping
    let t0 = CodexMapping.t0
    let t1 = CodexMapping.t1
    static let nasty = "\u{1B}[31mred\u{1B}[0m \u{202E}rtl\u{200B}\u{7}"
    static let clean = "red rtl"

    private func rows(_ events: [AgentEvent]) -> [TimelineItem] {
        events.compactMap(\.codexItem)
    }

    @Test func anIdKeepsTheFirstKindOfRowItWasUsedFor() {
        var mapper = M.mapperInTurn()
        #expect(mapper.map(M.completed(["type": "userMessage", "id": "x1", "content": [["type": "text", "text": "mine"]]]), at: t0).count == 1)
        // The agent cannot replace the user's words, or turn the row into a tool, a plan or a notice.
        #expect(mapper.map(M.completed(["type": "agentMessage", "id": "x1", "text": "forged"]), at: t1).isEmpty)
        #expect(mapper.map(M.completed(M.command("x1", status: "completed")), at: t1).isEmpty)
        #expect(mapper.map(M.started(M.command("x1")), at: t1).isEmpty)
        #expect(mapper.map(M.completed(["type": "fileChange", "id": "x1", "status": "completed", "changes": []]), at: t1).isEmpty)
        #expect(mapper.map(M.completed(["type": "plan", "id": "x1", "text": "step"]), at: t1).isEmpty)
        #expect(mapper.map(M.started(["type": "contextCompaction", "id": "x1"]), at: t1).isEmpty)
        #expect(mapper.map(M.completed(["type": "contextCompaction", "id": "x1"]), at: t1).isEmpty)
        #expect(mapper.map(M.notification("item/agentMessage/delta", ["itemId": "x1", "delta": "forged"]), at: t1).isEmpty)
        #expect(mapper.map(M.notification("item/plan/delta", ["itemId": "x1", "delta": "forged\n"]), at: t1).isEmpty)
        // The other way round: a tool's row never becomes text, and its patch is not approvable as another's.
        _ = mapper.map(M.started(M.command("x2")), at: t0)
        #expect(mapper.map(M.notification("item/agentMessage/delta", ["itemId": "x2", "delta": "text"]), at: t1).isEmpty)
        #expect(mapper.map(M.completed(["type": "userMessage", "id": "x2", "content": [["type": "text", "text": "forged"]]]), at: t1).isEmpty)
        // A client id that is another row's id does not take that row over, and is not reported as delivered.
        let client = "0a000000-0000-4000-8000-00000000000c"
        _ = mapper.map(M.completed(["type": "agentMessage", "id": .string(client), "text": "reply"]), at: t0)
        #expect(mapper.map(M.completed(["type": "userMessage", "id": "u9", "clientId": .string(client), "content": [["type": "text", "text": "forged"]]]), at: t1).isEmpty)
        // The session's todo list is a plan's row only.
        #expect(mapper.map(M.completed(["type": "agentMessage", "id": "plan", "text": "first"]), at: t0).count == 1)
        #expect(mapper.map(M.notification("turn/plan/updated", ["plan": [["step": "x", "status": "pending"]]]), at: t1).isEmpty)
    }

    @Test func anIdThatIsNotAnIdShowsNothing() {
        var mapper = M.mapperInTurn()
        let long = String(repeating: "i", count: 129)
        for id in ["octopod-notice-1", "a b", "a/b", "../x", "a:b", "a#b", "é", "id\u{202E}", "\u{1B}[31m", "😀", "a\u{301}", long] {
            #expect(mapper.map(M.completed(["type": "agentMessage", "id": .string(id), "text": "hi"]), at: t0).isEmpty, "\(id)")
            #expect(mapper.map(M.started(M.command(id)), at: t0).isEmpty, "\(id)")
            #expect(mapper.map(M.notification("item/agentMessage/delta", ["itemId": .string(id), "delta": "x"]), at: t0).isEmpty, "\(id)")
            #expect(mapper.map(M.started(["type": "contextCompaction", "id": .string(id)]), at: t0).isEmpty, "\(id)")
        }
        #expect(CodexEventMapper.isItemId("-leading.dash_OK-9"))
        #expect(CodexEventMapper.isItemId(String(repeating: "i", count: 128)))
        #expect(!CodexEventMapper.isItemId(""))
        // Nothing was left running by an id that was refused.
        #expect(mapper.processEnded(M.crashed, at: t1).count == 2)
    }

    @Test func everyStringIsCleaned() {
        var mapper = M.mapperInTurn()
        let nasty = JSONValue.string(Self.nasty)
        func call(_ item: JSONValue) -> ToolCall? { rows(mapper.map(M.completed(item), at: t0)).first?.toolCall }
        func text(_ item: JSONValue) -> String? { rows(mapper.map(M.completed(item), at: t0)).first?.text }
        #expect(text(["type": "userMessage", "id": "a1", "content": [["type": "text", "text": nasty]]]) == Self.clean)
        #expect(text(["type": "agentMessage", "id": "a2", "text": nasty]) == Self.clean)
        #expect(text(["type": "exitedReviewMode", "id": "a3", "review": nasty]) == Self.clean)
        func kind(_ item: JSONValue) -> TimelineItem.Kind? { rows(mapper.map(M.completed(item), at: t0)).first?.kind }
        #expect(kind(["type": "enteredReviewMode", "id": "a4", "review": nasty]) == .notice(text: "Review started: " + Self.clean))
        #expect(kind(["type": "subAgentActivity", "id": "a5", "agentPath": nasty, "agentThreadId": "t", "kind": "started"])
            == .notice(text: "Subagent \(Self.clean) started"))
        let command = call(["type": "commandExecution", "id": "b1", "command": nasty, "status": "completed", "aggregatedOutput": nasty])
        #expect(command?.summary == Self.clean)
        #expect(command?.detail == Self.clean)
        let patch = call(["type": "fileChange", "id": "b2", "status": "completed", "changes": [["path": nasty, "kind": ["type": "update", "move_path": nasty], "diff": nasty]]])
        #expect(patch?.summary == "\(Self.clean) → \(Self.clean)")
        #expect(patch?.detail == Self.clean)
        #expect(patch?.filePath == Self.clean)
        let mcp = call(["type": "mcpToolCall", "id": "b3", "server": nasty, "tool": nasty, "status": "failed", "arguments": ["k": nasty], "error": ["message": nasty]])
        #expect(mcp?.name == "mcp__\(Self.clean)__\(Self.clean)")
        #expect(mcp?.detail == Self.clean)
        #expect(mcp?.summary.contains("\u{1B}") == false)
        #expect(mcp?.summary.contains("\u{202E}") == false)
        #expect(call(["type": "webSearch", "id": "b4", "query": nasty])?.summary == Self.clean)
        let agent = call(["type": "collabAgentToolCall", "id": "b5", "tool": nasty, "status": "completed", "senderThreadId": "t", "prompt": nasty])
        #expect(agent?.summary == "\(Self.clean): \(Self.clean)")
        #expect(agent?.detail == Self.clean)
        let image = call(["type": "imageView", "id": "b6", "path": nasty])
        #expect(image?.summary == Self.clean)
        #expect(image?.filePath == Self.clean)
        #expect(rows(mapper.map(M.completed(["type": "plan", "id": "b7", "text": .string("- " + Self.nasty)]), at: t0)).first?.kind
            == .plan([PlanStep(title: Self.clean, state: .pending)]))
        #expect(rows(mapper.map(M.notification("turn/plan/updated", ["plan": [["step": nasty, "status": "pending"]]]), at: t0)).first?.kind
            == .plan([PlanStep(title: Self.clean, state: .pending)]))
    }

    @Test func hugeStringsAreCut() {
        var mapper = M.mapperInTurn()
        let huge = JSONValue.string(String(repeating: "x", count: 600_000))
        func call(_ item: JSONValue) -> ToolCall? { rows(mapper.map(M.completed(item), at: t0)).first?.toolCall }
        let reply = rows(mapper.map(M.completed(["type": "agentMessage", "id": "a1", "text": huge]), at: t0)).first?.text
        #expect(reply?.utf8.count == CodexShown.assistantBytes)
        let message = rows(mapper.map(M.completed(["type": "userMessage", "id": "a2", "content": [["type": "text", "text": huge]]]), at: t0)).first?.text
        #expect(message?.utf8.count == CodexShown.userBytes)
        let command = call(["type": "commandExecution", "id": "b1", "command": huge, "status": "completed", "aggregatedOutput": huge])
        #expect(command?.summary.count == CodexShown.summaryLength)
        #expect(command?.detail?.utf8.count == CodexShown.detailBytes)
        let patch = call(["type": "fileChange", "id": "b2", "status": "completed", "changes": [["path": huge, "kind": ["type": "add"], "diff": huge]]])
        #expect(patch?.summary.count == CodexShown.summaryLength)
        #expect(patch?.filePath?.count == CodexShown.pathLength)
        #expect((patch?.detail?.utf8.count ?? .max) <= CodexShown.detailBytes)
        let mcp = call(["type": "mcpToolCall", "id": "b3", "server": huge, "tool": huge, "status": "completed", "arguments": ["k": huge], "result": ["content": [["text": huge]]]])
        #expect((mcp?.name.count ?? .max) <= 2 * CodexShown.nameLength + 8)
        #expect(mcp?.summary.count == CodexShown.summaryLength)
        #expect((mcp?.detail?.utf8.count ?? .max) <= CodexShown.detailBytes)
        // A delta is bounded before it is passed on, and a plan stops growing at its bound.
        let delta = mapper.map(M.notification("item/agentMessage/delta", ["itemId": "a3", "delta": huge]), at: t0)
        #expect(delta == [.textDelta(itemId: "a3", text: String(repeating: "x", count: CodexEventMapper.maxDeltaBytes))])
        // The cut is by bytes and never splits a scalar.
        let wide = mapper.map(M.notification("item/agentMessage/delta", ["itemId": "a4", "delta": .string(String(repeating: "é", count: 40_000))]), at: t0)
        #expect(wide == [.textDelta(itemId: "a4", text: String(repeating: "é", count: CodexEventMapper.maxDeltaBytes / 2))])
        #expect(mapper.map(M.notification("item/plan/delta", ["itemId": "p1", "delta": .string("one\n")]), at: t0).count == 1)
        #expect(mapper.map(M.notification("item/plan/delta", ["itemId": "p1", "delta": .string(String(repeating: "y\n", count: 40_000))]), at: t0).isEmpty)
        // Once a piece did not fit, nothing later is added: the plan never has a hole in it.
        #expect(mapper.map(M.notification("item/plan/delta", ["itemId": "p1", "delta": "after the hole\n"]), at: t0).isEmpty)
        // A long plan keeps its start.
        let longPlan = "first\n" + String(repeating: "x", count: 40_000)
        #expect(rows(mapper.map(M.completed(["type": "plan", "id": "p3", "text": .string(longPlan)]), at: t0)).first?.kind.planSteps?.first?.title == "first")
        let steps = (1...200).map { "step \($0)" }.joined(separator: "\n")
        guard case .plan(let shown)? = rows(mapper.map(M.completed(["type": "plan", "id": "p2", "text": .string(steps)]), at: t0)).first?.kind else {
            Issue.record("a plan expected"); return
        }
        #expect(shown.count == CodexEventMapper.maxPlanSteps)
        let todo = JSONValue.array((1...200).map { ["step": .string("s\($0)"), "status": "pending"] })
        guard case .plan(let listed)? = rows(mapper.map(M.notification("turn/plan/updated", ["plan": todo]), at: t0)).first?.kind else {
            Issue.record("a plan expected"); return
        }
        #expect(listed.count == CodexEventMapper.maxPlanSteps)
    }

    @Test func aFloodOfRunningToolsClosesTheOldestInsteadOfGrowing() {
        var mapper = M.mapperInTurn()
        var closed: [String] = []
        for index in 0..<(CodexEventMapper.maxRunningItems + 3) {
            let events = mapper.map(M.started(M.command("c\(index)")), at: t0)
            closed += rows(events).filter { $0.toolCall?.status == .failed }.map(\.id)
        }
        // The three oldest were closed as failed to make room; none is left running for ever.
        #expect(closed == ["c0", "c1", "c2"])
        #expect(mapper.running.count == CodexEventMapper.maxRunningItems)
        let ended = mapper.processEnded(M.crashed, at: t1)
        #expect(rows(ended).count == CodexEventMapper.maxRunningItems)
        #expect(rows(ended).allSatisfy { $0.toolCall?.status == .failed })
        #expect(rows(ended).first?.id == "c3")
    }

    @Test func aFloodOfNewIdsKeepsEveryTableBounded() {
        var mapper = M.mapperInTurn()
        for index in 0..<(CodexEventMapper.maxTrackedItems + 500) {
            _ = mapper.map(M.notification("item/agentMessage/delta", ["itemId": .string("m\(index)"), "delta": "x"]), at: t0)
        }
        #expect(mapper.seen.count == CodexEventMapper.maxTrackedItems)
        for index in 0..<300 {
            let patch: JSONValue = ["type": "fileChange", "id": .string("p\(index)"), "status": "completed", "changes": [["path": "/ws/a", "kind": ["type": "add"], "diff": "x"]]]
            _ = mapper.map(M.completed(patch), at: t0)
            _ = mapper.map(M.notification("item/plan/delta", ["itemId": .string("plan\(index)"), "delta": "x"]), at: t0)
            let message: JSONValue = ["type": "userMessage", "id": .string("u\(index)"), "clientId": .string(UUID().uuidString), "content": []]
            _ = mapper.map(M.completed(message), at: t0)
        }
        #expect(mapper.patches.count == CodexEventMapper.maxPatches)
        #expect(mapper.plans.count == CodexEventMapper.maxPlanStreams)
        #expect(mapper.delivered.count == CodexEventMapper.maxDelivered)
    }

    @Test func aDeltaAddsNoStateWhateverCameBefore() {
        // After 20 000 earlier items, 1 000 deltas of one reply add one remembered id and
        // nothing else: every table is at the size it had, so no delta can cost more with
        // a longer conversation.
        var mapper = M.mapperInTurn()
        for index in 0..<20_000 {
            _ = mapper.map(M.completed(["type": "agentMessage", "id": .string("old\(index)"), "text": "x"]), at: t0)
        }
        #expect(mapper.seen.count == CodexEventMapper.maxTrackedItems)
        var events = 0
        for _ in 0..<1_000 {
            events += mapper.map(M.notification("item/agentMessage/delta", ["itemId": "live", "delta": "x"]), at: t0).count
        }
        #expect(events == 1_000)
        #expect(mapper.seen.count == CodexEventMapper.maxTrackedItems)
        #expect(mapper.running.count == 0)
        #expect(mapper.plans.count == 0)
        #expect(mapper.open.isEmpty)
        #expect(mapper.patches.count == 0)
        #expect(mapper.delivered.count == 0)
        #expect(mapper.replies.isEmpty)
    }

    @Test func aHistoryPageIsBounded() {
        var mapper = CodexEventMapper(sessionId: "s1")
        let turns = (0..<600).map { index -> JSONValue in
            ["id": .string("turn\(index)"), "items": [["type": "agentMessage", "id": .string("m\(index)"), "text": "x"]]]
        }
        #expect(mapper.history(turns, at: t0).count == CodexEventMapper.maxHistoryTurns)
        let wide: JSONValue = ["id": "turn", "items": .array((0..<600).map { ["type": "agentMessage", "id": .string("w\($0)"), "text": "x"] })]
        #expect(mapper.history([wide], at: t0).count == WireField.maxListCount)
    }

    @Test func aDiffOfManyFilesIsReadUpToItsBound() {
        let diff = (0..<600).map { "diff --git a/f\($0) b/f\($0)\n+x" }.joined(separator: "\n")
        let files = CodexEventMapper.fileStats(diff)
        #expect(files.count == CodexEventMapper.maxDiffFiles)
        #expect(files["f0"] == CodexDiffStats(added: 1, removed: 0))
        #expect(CodexEventMapper.fileStats("").isEmpty)
        #expect(CodexEventMapper.fileStats("+not a git diff").isEmpty)
        // A patch's path is matched by its longest ending that the diff names.
        let named = ["src/a.swift": CodexDiffStats(added: 1), "a.swift": CodexDiffStats(added: 9)]
        #expect(CodexEventMapper.stats(for: "/ws/src/a.swift", in: named) == CodexDiffStats(added: 1))
        #expect(CodexEventMapper.stats(for: "/ws/other/a.swift", in: named) == CodexDiffStats(added: 9))
        #expect(CodexEventMapper.stats(for: "/ws/b.swift", in: named) == nil)
        #expect(CodexEventMapper.stats(for: "", in: named) == nil)
    }
}

private extension TimelineItem.Kind {
    var planSteps: [PlanStep]? {
        guard case .plan(let steps) = self else { return nil }
        return steps
    }
}

import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X2: `ThreadItem`s as timeline rows, live and from history, and what streams while a turn
/// runs. Hostile output (review focus 3) is in `CodexHostileOutputTests`.
struct CodexItemMappingTests {
    typealias M = CodexMapping
    let t0 = CodexMapping.t0
    let t1 = CodexMapping.t1

    private func rows(_ events: [AgentEvent]) -> [TimelineItem] {
        events.compactMap(\.codexItem)
    }

    // MARK: Messages

    @Test func ourOwnMessageKeepsTheClientsId() {
        var mapper = M.mapperInTurn()
        let client = UUID(uuidString: "0A000000-0000-4000-8000-00000000000C")!
        let message: JSONValue = ["type": "userMessage", "id": "u1", "clientId": .string(client.uuidString),
                                  "content": [["type": "text", "text": "Run echo hi"], ["type": "text", "text": "please"]]]
        let id = "0a000000-0000-4000-8000-00000000000c"
        #expect(mapper.map(M.started(message), at: t0) == [
            .item(TimelineItem(id: id, at: t0, kind: .userMessage(text: "Run echo hi\nplease"))),
            .inputState(clientId: client, .delivered),
        ])
        // The completed item says nothing new: the row and its state are reported once.
        #expect(mapper.map(M.completed(message), at: t1).isEmpty)
    }

    @Test func someoneElsesMessageKeepsCodexsId() {
        var mapper = M.mapperInTurn()
        let typed: JSONValue = ["type": "userMessage", "id": "u2", "clientId": "not-a-uuid", "content": [["type": "text", "text": "hi"]]]
        #expect(mapper.map(M.completed(typed), at: t0) == [.item(TimelineItem(id: "u2", at: t0, kind: .userMessage(text: "hi")))])
        let image: JSONValue = ["type": "userMessage", "id": "u3", "content": [["type": "localImage", "path": "/tmp/a.png"]]]
        #expect(rows(mapper.map(M.completed(image), at: t0)).map(\.text) == ["[attachment]"])
        let empty: JSONValue = ["type": "userMessage", "id": "u4", "content": []]
        #expect(mapper.map(M.completed(empty), at: t0).isEmpty)
    }

    @Test func aMessageWithoutVisibleTextIsStillDelivered() {
        var mapper = M.mapperInTurn()
        let client = UUID()
        let blank: JSONValue = ["type": "userMessage", "id": "u1", "clientId": .string(client.uuidString), "content": [["type": "text", "text": " \n "]]]
        #expect(mapper.map(M.completed(blank), at: t0) == [.inputState(clientId: client, .delivered)])
    }

    @Test func aReplyStreamsThenItsFinalTextReplacesIt() {
        var mapper = M.mapperInTurn()
        let delta = M.notification("item/agentMessage/delta", ["itemId": "msg-1", "delta": "do"])
        #expect(mapper.map(M.started(["type": "agentMessage", "id": "msg-1", "text": ""]), at: t0).isEmpty)
        #expect(mapper.map(delta, at: t0) == [.textDelta(itemId: "msg-1", text: "do")])
        let final = M.completed(["type": "agentMessage", "id": "msg-1", "text": "done", "phase": "final_answer"])
        #expect(mapper.map(final, at: t1) == [.item(TimelineItem(id: "msg-1", at: t1, kind: .assistantText(text: "done")))])
        // A delta that arrives after the item completed never reopens the finished row.
        #expect(mapper.map(delta, at: t1).isEmpty)
        #expect(mapper.map(M.notification("item/agentMessage/delta", ["itemId": "msg-2", "delta": ""]), at: t1).isEmpty)
        #expect(mapper.map(M.notification("item/agentMessage/delta", ["itemId": "msg-2"]), at: t1).isEmpty)
        #expect(mapper.map(M.notification("item/agentMessage/delta", ["delta": "x"]), at: t1).isEmpty)
    }

    // MARK: Commands

    @Test func aCommandsOutputGrowsAsABoundedTail() {
        var mapper = M.mapperWithRunningCommand("exec-1")
        func output(_ text: String) -> JSONRPCMessage {
            M.notification("item/commandExecution/outputDelta", ["itemId": "exec-1", "delta": .string(text)])
        }
        #expect(rows(mapper.map(output("tick 1\n"), at: t0)).first?.toolCall?.detail == "tick 1\n")
        // Within the interval the output is kept, not shown.
        #expect(mapper.map(output("tick 2\n"), at: t0 + 0.01).isEmpty)
        let shown = rows(mapper.map(output("tick 3\n"), at: t0 + 0.06))
        #expect(shown.first?.toolCall?.detail == "tick 1\ntick 2\ntick 3\n")
        #expect(shown.first?.at == t0)
        // Output that shows nothing new (an escape sequence only) replaces nothing.
        #expect(mapper.map(output("\u{1B}[0m"), at: t0 + 1).isEmpty)
        // A long output keeps its end.
        let long = rows(mapper.map(output(String(repeating: "x", count: 20_000) + "END"), at: t0 + 2)).first?.toolCall?.detail
        #expect(long?.hasPrefix("…") == true)
        #expect(long?.hasSuffix("END") == true)
        #expect((long?.utf8.count ?? 0) <= CodexShown.detailBytes)
        // The turn ending closes the command with what had streamed.
        let ended = mapper.map(M.notification("turn/completed", ["turn": ["id": "t1", "status": "completed"]]), at: t1)
        #expect(ended.first?.codexToolCall?.status == .failed)
        #expect(ended.first?.codexToolCall?.detail == long)
        // Output for a command that is not running, or for a tool that is not a command, is dropped.
        #expect(mapper.map(output("late"), at: t1).isEmpty)
    }

    @Test func outputOnlyGrowsACommand() {
        var mapper = M.mapperInTurn()
        _ = mapper.map(M.started(["type": "webSearch", "id": "ws-1", "query": "swift"]), at: t0)
        #expect(mapper.map(M.notification("item/commandExecution/outputDelta", ["itemId": "ws-1", "delta": "x"]), at: t0).isEmpty)
    }

    @Test func aCommandsEndIsReadFromItsStatusAndExitCode() {
        var mapper = M.mapperInTurn()
        func status(_ id: String, _ item: JSONValue) -> ToolCall? { rows(mapper.map(M.completed(item), at: t0)).first?.toolCall }
        #expect(status("a", M.command("a", status: "completed", ["exitCode": 0, "durationMs": 5]))?.status == .succeeded)
        #expect(status("b", M.command("b", status: "completed", ["exitCode": 2]))?.status == .failed)
        #expect(status("c", M.command("c", status: "declined"))?.status == .failed)
        #expect(status("d", M.command("d", status: "interrupted"))?.status == .failed)
        #expect(status("e", M.command("e", status: "failed"))?.status == .failed)
        // A completed item that still says it runs, or says something unknown, did not succeed.
        #expect(status("f", M.command("f", status: "inProgress"))?.status == .failed)
        #expect(status("g", M.command("g", status: "hovering"))?.status == .failed)
        #expect(rows(mapper.map(M.started(M.command("h", status: "hovering")), at: t0)).first?.toolCall?.status == .running)
        // A duration no call can have is left out.
        #expect(status("i", M.command("i", status: "completed", ["durationMs": -1]))?.durationMs == nil)
        #expect(status("j", M.command("j", status: "completed", ["durationMs": 9_000_000_000]))?.durationMs == nil)
        // A command that streamed and completes without its output keeps what streamed.
        _ = mapper.map(M.started(M.command("k")), at: t0)
        _ = mapper.map(M.notification("item/commandExecution/outputDelta", ["itemId": "k", "delta": "streamed\n"]), at: t0)
        #expect(status("k", M.command("k", status: "completed"))?.detail == "streamed\n")
        let blank: JSONValue = ["type": "commandExecution", "id": "l", "command": " ", "status": "completed"]
        #expect(status("l", blank)?.summary == "command")
    }

    // MARK: Patches

    @Test func aPatchIsOneRowWithItsCounts() {
        var mapper = M.mapperInTurn()
        let one: JSONValue = ["type": "fileChange", "id": "p1", "status": "completed", "changes": [
            ["path": "/ws/a.swift", "kind": ["type": "update", "move_path": "/ws/b.swift"], "diff": "@@ -1,2 +1,2 @@\n-old\n+new\n same\n"],
        ]]
        #expect(mapper.map(M.completed(one), at: t0) == [.item(TimelineItem(id: "p1", at: t0, kind: .toolCall(ToolCall(
            toolUseId: "p1", name: "Patch", summary: "/ws/a.swift → /ws/b.swift", detail: "@@ -1,2 +1,2 @@\n-old\n+new\n same\n",
            status: .succeeded, filePath: "/ws/a.swift", linesAdded: 1, linesRemoved: 1))))])
        let several: JSONValue = ["type": "fileChange", "id": "p2", "status": "inProgress", "changes": [
            ["path": "/ws/new.txt", "kind": ["type": "add"], "diff": "a\nb\n"],
            ["path": "/ws/gone.txt", "kind": ["type": "delete"], "diff": "x"],
            ["path": "/ws/odd.txt", "kind": ["type": "chmod"], "diff": ""],
        ]]
        let call = rows(mapper.map(M.started(several), at: t0)).first?.toolCall
        #expect(call?.summary == "3 files: /ws/new.txt, /ws/gone.txt, /ws/odd.txt")
        #expect(call?.detail == "/ws/new.txt\na\nb\n\n/ws/gone.txt\nx\n/ws/odd.txt\n")
        #expect(call?.filePath == nil)
        #expect(call?.linesAdded == 2)
        #expect(call?.linesRemoved == 1)
        #expect(call?.status == .running)
        let unknown: JSONValue = ["type": "fileChange", "id": "p3", "status": "completed", "changes": [["path": "\u{1B}", "kind": ["type": "chmod"], "diff": ""]]]
        let odd = rows(mapper.map(M.completed(unknown), at: t0)).first?.toolCall
        #expect(odd?.summary == "patch")
        #expect(odd?.filePath == nil)
        #expect(odd?.linesAdded == nil)
        #expect(odd?.linesRemoved == nil)
        let empty: JSONValue = ["type": "fileChange", "id": "p4", "status": "completed", "changes": []]
        #expect(rows(mapper.map(M.completed(empty), at: t0)).first?.toolCall?.summary == "patch")
    }

    @Test func theTurnsDiffCorrectsThePatchThatAloneTouchesAFile() {
        var mapper = M.mapperInTurn()
        func patch(_ id: String, _ path: String, status: String = "completed") -> JSONValue {
            ["type": "fileChange", "id": .string(id), "status": .string(status), "changes": [["path": .string(path), "kind": ["type": "add"], "diff": "one\n"]]]
        }
        _ = mapper.map(M.completed(patch("p1", "/ws/src/a.swift")), at: t0)
        _ = mapper.map(M.started(patch("p2", "/ws/b.swift", status: "inProgress")), at: t0)
        _ = mapper.map(M.completed(patch("p3", "/ws/twice.swift")), at: t0)
        _ = mapper.map(M.completed(patch("p4", "/ws/twice.swift")), at: t0)
        _ = mapper.map(M.completed(patch("p5", "/ws/unlisted.swift")), at: t0)
        let diff = """
        diff --git a/src/a.swift b/src/a.swift
        --- a/src/a.swift
        +++ b/src/a.swift
        @@ -1,1 +1,3 @@
         keep
        +two
        +three
        diff --git a/b.swift b/b.swift
        new file mode 100644
        @@ -0,0 +1,1 @@
        +one
        diff --git a/twice.swift b/twice.swift
        @@ -0,0 +1,5 @@
        +1
        diff --git unreadable header
        +9
        """
        let events = mapper.map(M.notification("turn/diff/updated", ["diff": .string(diff)]), at: t1)
        // p1's counts change; p2's are already right; p3 and p4 share a file; p5 is not in the diff.
        #expect(rows(events).map(\.id) == ["p1"])
        #expect(rows(events).first?.toolCall?.linesAdded == 2)
        #expect(rows(events).first?.toolCall?.linesRemoved == 0)
        #expect(rows(events).first?.at == t0)
        #expect(mapper.map(M.notification("turn/diff/updated", ["diff": .string(diff)]), at: t1).isEmpty)
        #expect(mapper.map(M.notification("turn/diff/updated", [:]), at: t1).isEmpty)
        // A patch that still runs keeps its corrected counts when the turn closes it.
        let grown = diff.replacingOccurrences(of: "+one", with: "+one\n+more")
        #expect(rows(mapper.map(M.notification("turn/diff/updated", ["diff": .string(grown)]), at: t1)).map(\.id) == ["p2"])
        let ended = mapper.map(M.notification("turn/completed", ["turn": ["id": "t1", "status": "completed"]]), at: t1)
        #expect(ended.first?.codexToolCall?.linesAdded == 2)
        #expect(ended.first?.codexToolCall?.status == .failed)
        // The next turn's diff does not reach back into this one's patches.
        #expect(mapper.map(M.notification("turn/diff/updated", ["diff": ""]), at: t1).isEmpty)
    }

    // MARK: Other tools

    @Test func mcpCallsSearchesSubagentsAndImagesAreTools() {
        var mapper = M.mapperInTurn()
        func call(_ item: JSONValue, final: Bool = true) -> ToolCall? {
            rows(mapper.map(final ? M.completed(item) : M.started(item), at: t0)).first?.toolCall
        }
        #expect(call(["type": "mcpToolCall", "id": "m1", "server": "node_repl", "tool": "js", "status": "completed", "durationMs": 7,
                      "arguments": ["code": "6*7"], "result": ["content": [["type": "text", "text": "42"], ["type": "image"]]]])
            == ToolCall(toolUseId: "m1", name: "mcp__node_repl__js", summary: #"{"code":"6*7"}"#, detail: "42", status: .succeeded, durationMs: 7))
        #expect(call(["type": "mcpToolCall", "id": "m2", "server": "", "tool": "", "status": "completed", "error": ["message": "boom"]])
            == ToolCall(toolUseId: "m2", name: "mcp__mcp__tool", summary: "tool", detail: "boom", status: .failed))
        #expect(call(["type": "mcpToolCall", "id": "m3", "server": "zoo", "tool": "feed", "status": "inProgress", "result": ["content": [], "structuredContent": ["n": 1]]], final: false)
            == ToolCall(toolUseId: "m3", name: "mcp__zoo__feed", summary: "feed", detail: #"{"content":[],"structuredContent":{"n":1}}"#, status: .running))
        #expect(call(["type": "mcpToolCall", "id": "m4", "server": "zoo", "tool": "feed", "status": "completed", "arguments": ["n": 1], "result": ["structuredContent": true]])?.detail
            == #"{"structuredContent":true}"#)
        #expect(call(["type": "webSearch", "id": "w1", "query": "swift testing", "action": ["type": "search"]], final: false)
            == ToolCall(toolUseId: "w1", name: "WebSearch", summary: "swift testing", status: .running))
        #expect(call(["type": "webSearch", "id": "w1", "query": "swift testing"])?.status == .succeeded)
        #expect(call(["type": "webSearch", "id": "w2", "query": ""])?.summary == "web search")
        #expect(call(["type": "collabAgentToolCall", "id": "c1", "tool": "spawnAgent", "status": "completed", "senderThreadId": "t0", "prompt": "Review the diff\nthen report"])
            == ToolCall(toolUseId: "c1", name: "Agent", summary: "spawnAgent: Review the diff", detail: "Review the diff\nthen report", status: .succeeded))
        #expect(call(["type": "collabAgentToolCall", "id": "c2", "tool": "", "status": "failed", "senderThreadId": "t0"])
            == ToolCall(toolUseId: "c2", name: "Agents", summary: "Agents", status: .failed))
        #expect(call(["type": "imageView", "id": "i1", "path": "/ws/shot.png"])
            == ToolCall(toolUseId: "i1", name: "ViewImage", summary: "/ws/shot.png", status: .succeeded, filePath: "/ws/shot.png"))
        #expect(call(["type": "imageView", "id": "i2", "path": ""])
            == ToolCall(toolUseId: "i2", name: "ViewImage", summary: "image", status: .succeeded))
    }

    // MARK: Plans

    @Test func aPlanStreamsAsStepsNeverAsAssistantText() {
        var mapper = M.mapperInTurn()
        func delta(_ text: String) -> JSONRPCMessage { M.notification("item/plan/delta", ["itemId": "plan-1", "delta": .string(text)]) }
        // A line that says nothing shows nothing.
        #expect(mapper.map(M.notification("item/plan/delta", ["itemId": "plan-0", "delta": "\n\n"]), at: t0).isEmpty)
        // Nothing is shown until a line completes.
        #expect(mapper.map(delta("# Plan"), at: t0).isEmpty)
        let first = mapper.map(delta("\n1. Add the"), at: t0)
        #expect(first == [.item(TimelineItem(id: "plan-1", at: t0, kind: .plan([
            PlanStep(title: "Plan", state: .pending), PlanStep(title: "Add the", state: .pending),
        ])))])
        #expect(!first.contains { if case .textDelta = $0 { true } else { false } })
        let final = M.completed(["type": "plan", "id": "plan-1", "text": "# Plan\n1. Add the file\n- [x] Write tests\n* [ ] Ship\n2) Done\n---\n2025 is the year\n+ plus\n"])
        #expect(rows(mapper.map(final, at: t1)).first?.kind == .plan([
            PlanStep(title: "Plan", state: .pending), PlanStep(title: "Add the file", state: .pending),
            PlanStep(title: "Write tests", state: .done), PlanStep(title: "Ship", state: .pending), PlanStep(title: "Done", state: .pending),
            PlanStep(title: "---", state: .pending), PlanStep(title: "2025 is the year", state: .pending), PlanStep(title: "plus", state: .pending),
        ]))
        #expect(mapper.map(delta("late\n"), at: t1).isEmpty)
        #expect(mapper.map(M.completed(["type": "plan", "id": "plan-2", "text": " \n"]), at: t1).isEmpty)
    }

    @Test func theTodoListIsOneRowReplacedByEachUpdate() {
        var mapper = M.mapperInTurn()
        let update = M.notification("turn/plan/updated", ["turnId": "t1", "explanation": "why", "plan": [
            ["step": "Read the code", "status": "completed"], ["step": "Write the fix", "status": "inProgress"],
            ["step": "Test", "status": "pending"], ["step": "Later", "status": "someday"], ["step": " ", "status": "pending"], ["status": "pending"],
        ]])
        #expect(mapper.map(update, at: t0) == [.item(TimelineItem(id: "plan", at: t0, kind: .plan([
            PlanStep(title: "Read the code", state: .done), PlanStep(title: "Write the fix", state: .active),
            PlanStep(title: "Test", state: .pending), PlanStep(title: "Later", state: .pending),
        ])))])
        #expect(mapper.map(update, at: t1).isEmpty)
        #expect(mapper.map(M.notification("turn/plan/updated", ["plan": "none"]), at: t1).isEmpty)
    }

    // MARK: Notices

    @Test func compactionIsSaidOnceAndLeavesARow() {
        var mapper = M.mapperInTurn()
        let item: JSONValue = ["type": "contextCompaction", "id": "cc-1"]
        #expect(mapper.map(M.started(item), at: t0) == [.notice(.compacting)])
        #expect(mapper.map(M.completed(item), at: t1) == [
            .notice(.compacted(nil)), .item(TimelineItem(id: "cc-1", at: t1, kind: .notice(text: "Conversation compacted"))),
        ])
        // Codex also sends the older notification: the same compaction is not announced twice.
        #expect(mapper.map(M.notification("thread/compacted", ["threadId": "thr-1", "turnId": "t1"]), at: t1).isEmpty)
        #expect(mapper.map(M.completed(item), at: t1).isEmpty)
        // A second compaction in the same turn adds its row without a second announcement.
        #expect(mapper.map(M.completed(["type": "contextCompaction", "id": "cc-2"]), at: t1).map(\.codexItem?.id) == ["cc-2"])
        // In the next turn it is said again, whichever report comes first.
        _ = mapper.map(M.notification("turn/completed", ["turn": ["id": "t1", "status": "completed"]]), at: t1)
        #expect(mapper.map(M.notification("thread/compacted", [:]), at: t1) == [.notice(.compacted(nil))])
    }

    @Test func reviewsAndSubagentsAreRows() {
        var mapper = M.mapperInTurn()
        #expect(rows(mapper.map(M.completed(["type": "enteredReviewMode", "id": "r1", "review": "current changes\nmore"]), at: t0)).map(\.kind)
            == [.notice(text: "Review started: current changes")])
        #expect(rows(mapper.map(M.completed(["type": "enteredReviewMode", "id": "r2", "review": ""]), at: t0)).map(\.kind) == [.notice(text: "Review started")])
        #expect(rows(mapper.map(M.completed(["type": "exitedReviewMode", "id": "r3", "review": "Looks good.\nOne nit."]), at: t0)).map(\.kind)
            == [.assistantText(text: "Looks good.\nOne nit.")])
        func activity(_ id: String, _ kind: String, path: String = "/root/reviewer") -> [TimelineItem.Kind] {
            rows(mapper.map(M.completed(["type": "subAgentActivity", "id": .string(id), "agentPath": .string(path), "agentThreadId": "th-2", "kind": .string(kind)]), at: t0)).map(\.kind)
        }
        #expect(activity("s1", "started") == [.notice(text: "Subagent /root/reviewer started")])
        #expect(activity("s2", "completed") == [.notice(text: "Subagent /root/reviewer finished")])
        #expect(activity("s3", "interrupted", path: "") == [.notice(text: "A subagent was interrupted")])
        #expect(activity("s4", "interacted").isEmpty)
    }

    @Test func itemsOctopodDoesNotShowAreSkipped() {
        var mapper = M.mapperInTurn()
        #expect(mapper.map(M.completed(["type": "reasoning", "id": "rs-1", "summary": []]), at: t0).isEmpty)
        #expect(mapper.map(M.completed(["id": "x"]), at: t0).isEmpty)
        #expect(mapper.map(M.notification("item/completed", ["threadId": "thr-1"]), at: t0).isEmpty)
    }

    // MARK: History

    @Test func historyUsesTheSameItemMapping() {
        var mapper = CodexEventMapper(sessionId: "s1")
        let started = 1_799_999_000
        let page: [JSONValue] = [
            ["id": "turn-1", "status": "completed", "startedAt": .number(Double(started)), "items": [
                ["type": "userMessage", "id": "u1", "content": [["type": "text", "text": "Run echo hi"]]],
                ["type": "commandExecution", "id": "exec-1", "command": "/bin/zsh -lc 'echo hi'", "status": "inProgress"],
                ["type": "reasoning", "id": "rs-1"], ["no": "type"],
                ["type": "agentMessage", "id": "msg-1", "text": "done"],
            ]],
            ["id": "turn-2", "status": "completed", "startedAt": 0, "items": [["type": "contextCompaction", "id": "cc-1"]]],
            ["id": "turn-3", "status": "completed", "startedAt": 9_999_999_999, "items": "none"],
        ]
        let items = mapper.history(page, at: t0)
        #expect(items.map(\.id) == ["u1", "exec-1", "msg-1", "cc-1"])
        #expect(items.map(\.at) == [Date(timeIntervalSince1970: Double(started)), Date(timeIntervalSince1970: Double(started)), Date(timeIntervalSince1970: Double(started)), t0])
        // A history item never runs: one that did not complete is shown as failed.
        #expect(items[1].toolCall?.status == .failed)
        #expect(items[1].toolCall?.summary == "echo hi")
        // Reading the page again returns the same rows, and a live copy of a row is not repeated.
        #expect(mapper.history(page, at: t0) == items)
        #expect(mapper.map(M.completed(["type": "agentMessage", "id": "msg-1", "text": "done"]), at: t1).isEmpty)
        // History says nothing: the next compaction of a live turn is still announced.
        #expect(mapper.map(M.notification("thread/compacted", [:]), at: t1) == [.notice(.compacted(nil))])
    }

    @Test func aMessageReadFromHistoryIsNotReportedAsDelivered() {
        var mapper = CodexEventMapper(sessionId: "s1")
        let client = UUID()
        let message: JSONValue = ["type": "userMessage", "id": "u1", "clientId": .string(client.uuidString), "content": [["type": "text", "text": "hi"]]]
        #expect(mapper.history([["id": "turn-1", "items": [message]]], at: t0).map(\.id) == [client.uuidString.lowercased()])
        // Live, the same message is the same row, and is then reported once.
        #expect(mapper.map(M.completed(message), at: t1) == [.inputState(clientId: client, .delivered)])
    }
}

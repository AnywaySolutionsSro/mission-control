import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// C2: assistant text, streamed deltas, tool calls and their results (`ClaudeEventMapper+Tools`).
struct ClaudeToolMappingTests {
    typealias H = MapperHarness
    let t0 = H.t0
    let t1 = H.t1

    // MARK: Text

    @Test func streamedTextLandsOnTheFinalItem() {
        var mapper = H.runningMapper()
        // Block 0 is thinking: the first text block streams at index 1.
        #expect(mapper.map(H.delta("Hel", index: 1), at: t0) == [.textDelta(itemId: "msg_1:t0", text: "Hel")])
        #expect(mapper.map(H.delta("lo", index: 1), at: t0) == [.textDelta(itemId: "msg_1:t0", text: "lo")])
        #expect(mapper.map(H.delta("Next", index: 3), at: t0) == [.textDelta(itemId: "msg_1:t1", text: "Next")])
        // The CLI then writes each block as its own assistant line of the same message.
        #expect(mapper.map(H.assistant(#"{"type":"thinking","thinking":"hm"}"#, uuid: "a-0"), at: t1).isEmpty)
        #expect(mapper.map(H.assistant(#"{"type":"text","text":"Hello"}"#, uuid: "a-1"), at: t1)
            == [.item(TimelineItem(id: "msg_1:t0", at: t1, kind: .assistantText(text: "Hello")))])
        #expect(mapper.map(H.assistant(#"{"type":"text","text":"Next"}"#, uuid: "a-2"), at: t1)
            == [.item(TimelineItem(id: "msg_1:t1", at: t1, kind: .assistantText(text: "Next")))])
        // Another message counts its own blocks.
        #expect(mapper.map(H.delta("x", messageId: "msg_2"), at: t0) == [.textDelta(itemId: "msg_2:t0", text: "x")])
    }

    @Test func aMessageWithoutAnApiIdIsKeyedByItsLine() {
        var mapper = H.runningMapper()
        let two = #"{"type":"text","text":"one"},{"type":"text","text":"two"}"#
        #expect(H.items(mapper.map(H.assistant(two, messageId: nil, uuid: "line-1"), at: t0)).map(\.id) == ["line-1:t0", "line-1:t1"])
        #expect(mapper.map(H.assistant(two, messageId: nil, uuid: nil), at: t0).isEmpty)
    }

    @Test func textThatCannotBePlacedIsDropped() {
        var mapper = H.runningMapper()
        // No message has started, so a delta without a message id has no place.
        #expect(mapper.map(H.delta("x", messageId: nil), at: t0).isEmpty)
        #expect(mapper.map(H.delta("x", index: nil), at: t0).isEmpty)
        #expect(mapper.map(H.delta("", index: 0), at: t0).isEmpty)
        // A plan or a tool input streams as JSON, never as the assistant's words.
        #expect(mapper.map(H.delta("{\\\"plan\\\":", type: "input_json_delta"), at: t0).isEmpty)
        #expect(mapper.map(H.line(#"{"type":"stream_event","event":{"type":"message_stop"}}"#), at: t0).isEmpty)
        // An empty block is not an item and is not counted; one that only cleans to nothing is counted.
        #expect(mapper.map(H.assistant(#"{"type":"text","text":""}"#), at: t0).isEmpty)
        #expect(mapper.map(H.assistant(#"{"type":"text","text":"\u202e"}"#), at: t0).isEmpty)
        #expect(H.items(mapper.map(H.assistant(#"{"type":"text","text":"real"}"#), at: t0)).map(\.id) == ["msg_1:t1"])
    }

    @Test func textIsCleanedAndBounded() {
        var mapper = H.runningMapper()
        let hostile = mapper.map(H.assistant(#"{"type":"text","text":"\#(H.hostile)\r\nnext"}"#), at: t0)
        #expect(H.items(hostile).map(\.kind) == [.assistantText(text: "redtxt\nnext")])
        let long = String(repeating: "a", count: ClaudeEventMapper.maxAssistantTextBytes + 10)
        guard case .assistantText(let text)? = H.items(mapper.map(H.assistant(#"{"type":"text","text":"\#(long)"}"#), at: t0)).first?.kind
        else { Issue.record("no text"); return }
        #expect(text.utf8.count == ClaudeEventMapper.maxAssistantTextBytes)
        // A delta is passed on whole (an escape may span two) but never unbounded.
        let big = String(repeating: "b", count: ClaudeEventMapper.maxDeltaCharacters + 5)
        guard case .textDelta(_, let piece)? = mapper.map(H.delta(big, messageId: "msg_9"), at: t0).first
        else { Issue.record("no delta"); return }
        #expect(piece.count == ClaudeEventMapper.maxDeltaCharacters)
    }

    @Test func onlySoManyStreamedBlocksPerMessageAreFollowed() {
        var mapper = H.runningMapper()
        for index in 0..<ClaudeEventMapper.maxTextBlocks { _ = mapper.map(H.delta("x", index: index), at: t0) }
        #expect(mapper.map(H.delta("x", index: 9_999), at: t0).isEmpty)
        #expect(mapper.map(H.delta("y", index: 3), at: t0) == [.textDelta(itemId: "msg_1:t3", text: "y")])
    }

    // MARK: Tool calls

    @Test func subagentItemsCarryTheirParent() {
        var mapper = H.runningMapper()
        let events = mapper.map(H.toolUse("toolu_2", parent: "toolu_parent"), at: t0)
        #expect(H.toolCalls(events).first?.parentToolUseId == "toolu_parent")
        #expect(events == [H.call("toolu_2", parent: "toolu_parent")])
        #expect(mapper.map(H.toolResult("toolu_2"), at: t1)
            == [H.call("toolu_2", detail: "hi", status: .succeeded, durationMs: 2_000, parent: "toolu_parent")])
        // A subagent's words and task list are not the conversation's.
        #expect(mapper.map(H.assistant(#"{"type":"text","text":"pong"}"#, parent: "toolu_parent"), at: t0).isEmpty)
        #expect(mapper.map(H.delta("po", parent: "toolu_parent"), at: t0).isEmpty)
        let todos = #"{"todos":[{"content":"sub step","status":"pending"}]}"#
        #expect(mapper.map(H.toolUse("toolu_3", name: "TodoWrite", input: todos, parent: "toolu_parent"), at: t0).isEmpty)
        #expect(mapper.map(H.toolResult("toolu_3"), at: t0).isEmpty)
    }

    @Test func aParentMustBeAToolId() {
        var mapper = H.runningMapper()
        for parent in ["plan", "11111111-1111-4111-8111-111111111111", "msg_1:t0"] {
            #expect(mapper.map(H.toolUse("toolu_2", parent: parent), at: t0).isEmpty)
            #expect(mapper.map(H.toolResult("toolu_2"), at: t0).isEmpty)
        }
    }

    @Test func aSubagentsCallOutlivesTheTurn() {
        // A background subagent keeps working after the main turn's result.
        var mapper = H.runningMapper()
        _ = mapper.map(H.toolUse("toolu_main"), at: t0)
        _ = mapper.map(H.toolUse("toolu_sub", parent: "toolu_parent"), at: t0)
        _ = mapper.map(H.result(), at: t0)
        #expect(mapper.map(H.toolResult("toolu_main"), at: t0).isEmpty)
        #expect(H.toolCalls(mapper.map(H.toolResult("toolu_sub"), at: t0)).map(\.status) == [.succeeded])
    }

    @Test func aDeltaWithoutAMessageIdBelongsToTheMessageThatStarted() {
        var mapper = H.runningMapper()
        let start = #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg_s"}},"parent_tool_use_id":null}"#
        #expect(mapper.map(H.line(start), at: t0).isEmpty)
        #expect(mapper.map(H.delta("x", messageId: nil), at: t0) == [.textDelta(itemId: "msg_s:t0", text: "x")])
        // A subagent's message is not the conversation's: it does not become the fallback.
        let sub = #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg_sub"}},"parent_tool_use_id":"toolu_parent"}"#
        _ = mapper.map(H.line(sub), at: t0)
        #expect(mapper.map(H.delta("y", messageId: nil), at: t0) == [.textDelta(itemId: "msg_s:t0", text: "y")])
        // A line's own id always wins.
        #expect(mapper.map(H.delta("w", messageId: "msg_2"), at: t0) == [.textDelta(itemId: "msg_2:t0", text: "w")])
    }

    @Test func aDeltaWithoutAMessageIdIsDroppedOnceItsMessageIsOver() {
        let start = #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg_s"}},"parent_tool_use_id":null}"#
        let stop = #"{"type":"stream_event","event":{"type":"message_stop"},"parent_tool_use_id":null}"#
        // After the message's stop.
        var stopped = H.runningMapper()
        _ = stopped.map(H.line(start), at: t0)
        _ = stopped.map(H.line(stop), at: t0)
        #expect(stopped.map(H.delta("late", messageId: nil), at: t0).isEmpty)
        // A subagent's stop does not end the conversation's message.
        var nested = H.runningMapper()
        _ = nested.map(H.line(start), at: t0)
        _ = nested.map(H.line(#"{"type":"stream_event","event":{"type":"message_stop"},"parent_tool_use_id":"toolu_parent"}"#), at: t0)
        #expect(nested.map(H.delta("x", messageId: nil), at: t0) == [.textDelta(itemId: "msg_s:t0", text: "x")])
        // After the turn's result, even without a stop: never onto the finished reply.
        var ended = H.runningMapper()
        _ = ended.map(H.line(start), at: t0)
        _ = ended.map(H.result(), at: t0)
        #expect(ended.map(H.delta("late", messageId: nil), at: t0).isEmpty)
        // A new start without an id replaces the last one: its deltas have no place.
        var unnamed = H.runningMapper()
        _ = unnamed.map(H.line(start), at: t0)
        _ = unnamed.map(H.line(#"{"type":"stream_event","event":{"type":"message_start"}}"#), at: t0)
        #expect(unnamed.map(H.delta("z", messageId: nil), at: t0).isEmpty)
    }

    @Test func everyStringOfACallIsCleaned() {
        var mapper = H.runningMapper()
        let input = #"{"file_path":"/ws/\#(H.hostile).txt","content":"x"}"#
        let started = mapper.map(H.toolUse(name: "Write", input: input), at: t0)
        #expect(started == [H.call(name: "Write", summary: "/ws/redtxt.txt", filePath: "/ws/redtxt.txt")])
        let finished = mapper.map(H.toolResult(content: #""\#(H.hostile)\nok""#, structured: #"{"type":"create","content":"a\nb\n"}"#), at: t0)
        #expect(finished == [H.call(
            name: "Write", summary: "/ws/redtxt.txt", detail: "redtxt\nok", status: .succeeded, durationMs: 0,
            filePath: "/ws/redtxt.txt", added: 2, removed: 0)])
        // A name is display text too.
        let named = mapper.map(H.toolUse("toolu_4", name: #"mcp__x__\u202ego"#, input: "{}"), at: t0)
        #expect(named == [H.call("toolu_4", name: "mcp__x__go", summary: "x · go")])
        // No input at all is an empty one.
        let bare = mapper.map(H.assistant(#"{"type":"tool_use","id":"toolu_5","name":"Bash"}"#), at: t0)
        #expect(bare == [H.call("toolu_5", summary: "Bash", whole: false)])
        // Numbers in an input are read like any other value.
        let timed = mapper.map(H.toolUse("toolu_7", input: #"{"command":"make","timeout":5}"#), at: t0)
        #expect(timed == [H.call("toolu_7", summary: "make")])
    }

    @Test func aResultFillsInTheCall() {
        var mapper = H.runningMapper()
        _ = mapper.map(H.toolUse(name: "Edit", input: #"{"file_path":"/ws/a.txt"}"#), at: t0)
        let patch = #"{"structuredPatch":[{"lines":["+a","+b","-c"," d"]}],"userModified":true}"#
        #expect(mapper.map(H.toolResult(content: #"[{"type":"text","text":"edited"}]"#, structured: patch), at: t1) == [H.call(
            name: "Edit", summary: "/ws/a.txt", detail: "edited", status: .succeeded, durationMs: 2_000,
            filePath: "/ws/a.txt", added: 2, removed: 1, userModified: true)])
        // A failure keeps no line counts; a clock that went back gives no negative time.
        _ = mapper.map(H.toolUse("toolu_6", name: "Edit", input: #"{"file_path":"/ws/a.txt"}"#), at: t1)
        #expect(mapper.map(H.toolResult("toolu_6", content: "null", isError: true, structured: patch), at: t0) == [
            .item(TimelineItem(id: "toolu_6", at: t1, kind: .toolCall(ToolCall(
                toolUseId: "toolu_6", name: "Edit", summary: "/ws/a.txt", status: .failed, durationMs: 0,
                filePath: "/ws/a.txt", userModified: true)))),
        ])
        // A result for a call nobody saw, or seen twice, adds nothing.
        #expect(mapper.map(H.toolResult("toolu_404"), at: t0).isEmpty)
        #expect(mapper.map(H.toolResult("toolu_6"), at: t0).isEmpty)
    }

    @Test func severalResultsInOneLineShareNoStructuredOutput() {
        var mapper = H.runningMapper()
        _ = mapper.map(H.toolUse("toolu_a", name: "Write", input: #"{"file_path":"/ws/a"}"#), at: t0)
        _ = mapper.map(H.toolUse("toolu_b", name: "Write", input: #"{"file_path":"/ws/b"}"#), at: t0)
        let both = H.line(
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_a","content":"ok"},"#
                + #"{"type":"tool_result","tool_use_id":"toolu_b","content":"ok"}]},"tool_use_result":{"type":"create","content":"x\n"}}"#)
        let calls = H.toolCalls(mapper.map(both, at: t0))
        #expect(calls.map(\.toolUseId) == ["toolu_a", "toolu_b"])
        #expect(calls.map(\.linesAdded) == [nil, nil])
    }

    @Test func aQuestionCallShowsItsQuestionAndItsAnswer() throws {
        var mapper = H.runningMapper()
        let input = #"{"questions":[{"question":"Which color?","header":"Color","options":[{"label":"red"},{"label":"blue"}]}]}"#
        let asked = try #require(H.toolCalls(mapper.map(H.toolUse(name: "AskUserQuestion", input: input), at: t0)).first)
        #expect(asked.question?.items.map(\.question) == ["Which color?"])
        #expect(asked.question?.answers == nil)
        let answers = #"{"questions":[{"question":"Which color?","options":[{"label":"red"},{"label":"blue"}]}],"answers":{"Which color?":"blue"}}"#
        let answered = try #require(H.toolCalls(mapper.map(H.toolResult(structured: answers), at: t0)).first)
        #expect(answered.question?.answers == [QuestionAnswer(selected: [1])])
        // A skipped question fails, and keeps no answers.
        _ = mapper.map(H.toolUse("toolu_q", name: "AskUserQuestion", input: input), at: t0)
        let skipped = try #require(H.toolCalls(mapper.map(H.toolResult("toolu_q", isError: true, structured: answers), at: t0)).first)
        #expect(skipped.status == .failed)
        #expect(skipped.question?.answers == nil)
    }

    @Test func toolIdsStayInTheirOwnNamespace() {
        var mapper = H.runningMapper()
        // Ids that could replace a message, the plan or a notice are not calls.
        for id in ["plan", "11111111-1111-4111-8111-111111111111", "msg_1:t0", "notice:claude:1"] {
            #expect(mapper.map(H.toolUse(id), at: t0).isEmpty)
            #expect(mapper.map(H.toolResult(id), at: t0).isEmpty)
        }
        #expect(mapper.map(H.toolUse("toolu_ok"), at: t0) == [H.call("toolu_ok")])
    }

    @Test func onlySoManyCallsWaitForAResult() {
        var mapper = H.runningMapper()
        for index in 0...ClaudeEventMapper.maxPendingCalls { _ = mapper.map(H.toolUse("toolu_\(index)"), at: t0) }
        #expect(mapper.map(H.toolResult("toolu_0"), at: t0).isEmpty)
        #expect(H.toolCalls(mapper.map(H.toolResult("toolu_1"), at: t0)).map(\.status) == [.succeeded])
    }

    @Test func aTurnEndingForgetsItsOpenCalls() {
        var mapper = H.runningMapper()
        _ = mapper.map(H.toolUse(), at: t0)
        _ = mapper.map(H.result("error_during_execution", isError: true), at: t0)
        #expect(mapper.map(H.toolResult(), at: t0).isEmpty)
    }

    // MARK: The plan

    @Test func aTodoListIsThePlan() {
        var mapper = H.runningMapper()
        let todos = #"{"todos":[{"content":"\#(H.hostile)","status":"completed"},{"content":"Write tests","status":"in_progress","activeForm":"Writing tests"}]}"#
        #expect(mapper.map(H.toolUse(name: "TodoWrite", input: todos), at: t0) == [H.plan([
            PlanStep(title: H.cleaned, state: .done), PlanStep(title: "Writing tests", state: .active),
        ])])
        #expect(mapper.map(H.toolResult(), at: t0).isEmpty)
    }

    @Test func tasksBuildThePlanWhenTheirResultsArrive() {
        var mapper = H.runningMapper()
        #expect(mapper.map(H.toolUse("toolu_c", name: "TaskCreate", input: #"{"subject":"Ship it"}"#), at: t0).isEmpty)
        #expect(mapper.map(H.toolResult("toolu_c", structured: #"{"task":{"id":"7"}}"#), at: t1)
            == [H.plan([PlanStep(title: "Ship it", state: .pending)], at: t1)])
        #expect(mapper.map(H.toolUse("toolu_u", name: "TaskUpdate", input: #"{"taskId":"7","status":"completed"}"#), at: t0).isEmpty)
        #expect(mapper.map(H.toolResult("toolu_u"), at: t1) == [H.plan([PlanStep(title: "Ship it", state: .done)], at: t1)])
        // A failed change changes nothing, and reading the list shows nothing.
        _ = mapper.map(H.toolUse("toolu_f", name: "TaskCreate", input: #"{"subject":"Never"}"#), at: t0)
        #expect(mapper.map(H.toolResult("toolu_f", isError: true), at: t0).isEmpty)
        _ = mapper.map(H.toolUse("toolu_g", name: "TaskUpdate", input: #"{"taskId":"7","status":"deleted"}"#), at: t0)
        #expect(mapper.map(H.toolResult("toolu_g", isError: true), at: t0).isEmpty)
        #expect(mapper.map(H.toolUse("toolu_l", name: "TaskList", input: "{}"), at: t0).isEmpty)
        #expect(mapper.map(H.toolResult("toolu_l"), at: t0).isEmpty)
    }
}

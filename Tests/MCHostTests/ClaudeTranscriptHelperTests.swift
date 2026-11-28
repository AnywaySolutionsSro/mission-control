import Foundation
import MCProtocol
import Testing
@testable import MCHost

private func peek(_ line: String) -> String? {
    let substring = Substring(line)
    return ClaudeRecordPeek.typeRange(in: substring).map { String(substring[$0]) }
}

@Suite struct ClaudeRecordPeekTests {
    @Test func findsTheTopLevelType() {
        #expect(peek(#"{"type":"user"}"#) == "user")
        #expect(peek(" {\n \"a\" : 1 , \"type\" : \"assistant\" }") == "assistant")
        #expect(peek(#"{"a":null,"b":true,"c":-1.5e3,"type":"x"}"#) == "x")
    }

    @Test func skipsNestedTypes() {
        #expect(peek(#"{"m":{"type":"user","c":[{"type":"text"},"]"]},"type":"attachment"}"#) == "attachment")
        #expect(peek(#"{"m":{"type":"user"}}"#) == nil)
    }

    @Test func handlesEscapes() {
        #expect(peek(#"{"k\"ey":"v\"al","type":"user"}"#) == "user")
        #expect(peek(#"{"ty\u0070e":"user"}"#) == nil)
        #expect(peek(#"{"type":"us\"er"}"#) == #"us\"er"#)
    }

    @Test func aNonStringTypeIsSkippedForALaterOne() {
        #expect(peek(#"{"type":3,"type":"user"}"#) == "user")
        #expect(peek(#"{"type":3}"#) == nil)
    }

    @Test(arguments: [
        "", "[]", "\"type\"", "{", "{a:1}", #"{"type""#, #"{"type" "user"}"#, #"{"a":"#, #"{"a":,"#,
        #"{"a":1"#, #"{"a":1;"type":"user"}"#, #"{"a":"x"#, #"{"a":"x\"#, #"{"a":{"b":1"#,
        #"{"a":["x]}"#, #"{"type":"user"#,
    ])
    func malformedLinesHaveNoType(_ line: String) {
        #expect(peek(line) == nil)
    }
}

@Suite struct ClaudeJSONTests {
    @Test func timestamps() {
        #expect(ClaudeJSON.timestamp("2026-11-28T10:00:00.123Z") != nil)
        #expect(ClaudeJSON.timestamp("2026-11-28T10:00:00Z") != nil)
        #expect(ClaudeJSON.timestamp("2026-11-28") == nil)
        #expect(ClaudeJSON.timestamp(String(repeating: "9", count: 65)) == nil)
        #expect(ClaudeJSON.timestamp(1_700_000_000) == nil)
    }

    @Test func identifiers() {
        #expect(ClaudeJSON.identifier("toolu_01AbC-9.x:1") == "toolu_01AbC-9.x:1")
        #expect(ClaudeJSON.identifier("") == nil)
        #expect(ClaudeJSON.identifier(String(repeating: "a", count: 129)) == nil)
        #expect(ClaudeJSON.identifier(String(repeating: "a", count: 128)) != nil)
        #expect(ClaudeJSON.identifier("a/b") == nil)
        #expect(ClaudeJSON.identifier("a\u{202E}") == nil)
        #expect(ClaudeJSON.identifier(7) == nil)
        #expect(ClaudeJSON.looseIdentifier(7) == "7")
        #expect(ClaudeJSON.looseIdentifier("t-1") == "t-1")
    }

    @Test func blocks() {
        #expect(ClaudeJSON.blocks(nil).isEmpty)
        #expect(ClaudeJSON.blocks(Array(repeating: 1, count: 600)).count == ClaudeJSON.maxBlocks)
        #expect((ClaudeJSON.blocks("hi").first as? ClaudeJSON.Object)?["text"] as? String == "hi")
    }
}

@Suite struct ClaudeToolSummaryTests {
    private func summary(_ name: String, _ input: ClaudeJSON.Object = [:]) -> String {
        ClaudeToolSummary.summary(toolName: name, input: input)
    }

    @Test func perToolSummaries() {
        #expect(summary("Bash", ["command": "\n\n  ls -la\nrm x"]) == "ls -la")
        #expect(summary("Bash", ["command": "\n\n"]) == "Bash")
        #expect(summary("Bash") == "Bash")
        #expect(summary("Read", ["file_path": "/a/b"]) == "/a/b")
        #expect(summary("NotebookEdit", ["notebook_path": "/n.ipynb"]) == "/n.ipynb")
        #expect(summary("Glob", ["pattern": "**/*.swift"]) == "**/*.swift")
        #expect(summary("Skill", ["skill": "pdf"]) == "pdf")
        #expect(summary("Task", ["description": "Look around"]) == "Look around")
        #expect(summary("AskUserQuestion", ["questions": [["question": "Which one?"]]]) == "Which one?")
        #expect(summary("AskUserQuestion", ["questions": []]) == "AskUserQuestion")
        #expect(summary("mcp__srv__do__thing") == "srv · do__thing")
        #expect(summary("mcp__odd") == "mcp__odd")
        #expect(summary("Monitor", ["x": "y"]) == "Monitor")
    }

    @Test func urls() {
        #expect(summary("WebFetch", ["url": "https://example.com"]) == "example.com")
        #expect(summary("WebFetch", ["url": "not a url"]) == "not a url")
        #expect(summary("WebFetch", ["url": "file:///etc/hosts"]) == "file:///etc/hosts")
        #expect(summary("WebFetch", ["url": "mailto:x@y"]) == "mailto:x@y")
        #expect(summary("WebFetch") == "WebFetch")
    }

    @Test func emptyOrHiddenTextFallsBackToTheName() {
        #expect(summary("Read", ["file_path": " \u{200B} "]) == "Read")
        #expect(summary("") == ClaudeToolSummary.fallbackName)
        #expect(ClaudeToolSummary.displayName("\u{202E}") == "tool")
        #expect(summary(String(repeating: "x", count: 1000)).count == ClaudeToolSummary.maxSummaryLength)
    }

    @Test func filePaths() {
        #expect(ClaudeToolSummary.filePath(toolName: "Edit", input: ["file_path": "/a"]) == "/a")
        #expect(ClaudeToolSummary.filePath(toolName: "Edit", input: ["file_path": 3]) == nil)
        #expect(ClaudeToolSummary.filePath(toolName: "Edit", input: ["file_path": "\u{1B}[0m"]) == nil)
        #expect(ClaudeToolSummary.filePath(toolName: "Bash", input: ["file_path": "/a"]) == nil)
    }
}

@Suite struct ClaudeToolResultTests {
    @Test func details() {
        #expect(ClaudeToolResult.detail(nil) == nil)
        #expect(ClaudeToolResult.detail(5) == nil)
        #expect(ClaudeToolResult.detail("") == nil)
        #expect(ClaudeToolResult.detail([3, ["type": "tool_reference", "tool_name": "x"], ["type": "text", "text": 4]]) == nil)
        #expect(ClaudeToolResult.detail([["type": "text", "text": "a"], ["type": "image"]]) == "a\n[image]")
    }

    @Test func persistedOutputShowsItsPreview() {
        #expect(ClaudeToolResult.detail("<persisted-output>Output too large (1KB).\n\nPreview (first 2KB):\nhead") == "head")
        #expect(ClaudeToolResult.detail("<persisted-output>Output too large (1KB).</persisted-output>") == "Output too large (1KB).")
        #expect(ClaudeToolResult.detail("<persisted-output>big\nPreview</persisted-output>") == "big\nPreview")
    }

    @Test func toolUseErrorIsUnwrapped() {
        #expect(ClaudeToolResult.detail("<tool_use_error>nope</tool_use_error>") == "nope")
        #expect(ClaudeToolResult.detail("Exit code 1 <tool_use_error>") == "Exit code 1 <tool_use_error>")
    }

    @Test func lineCounts() {
        let counts = { (name: String, result: Any?) in
            ClaudeToolResult.lineCounts(toolName: name, toolUseResult: result).map { [$0.added, $0.removed] }
        }
        let patch: [String: Any] = ["structuredPatch": ["x", ["lines": 3], ["lines": [1, "", "+a", "-b", " c", "-d"]]]]
        #expect(counts("Edit", patch) == [1, 2])
        #expect(counts("Read", patch) == nil)
        #expect(counts("Edit", "string result") == nil)
        #expect(counts("Edit", ["structuredPatch": [], "type": "update"]) == nil)
        #expect(counts("Write", ["type": "create", "content": ""]) == [0, 0])
        #expect(counts("Write", ["type": "create", "content": "a\nb\n"]) == [2, 0])
        #expect(counts("Write", ["type": "create"]) == nil)
    }
}

@Suite struct ClaudePlanTests {
    private func kind(_ name: String, _ input: ClaudeJSON.Object) -> ClaudeToolKind {
        ClaudeToolKind.of(toolName: name, input: input)
    }

    @Test func todoSteps() {
        let steps = ClaudePlan.todoSteps(["todos": [
            7, ["status": "pending"], ["content": "a", "status": "deleted"], ["content": "b", "status": "weird"],
            ["content": "c", "status": "in_progress"], ["content": "d", "status": "completed", "activeForm": "D-ing"],
        ]])
        #expect(steps == [
            PlanStep(title: "b", state: .pending), PlanStep(title: "c", state: .active), PlanStep(title: "d", state: .done),
        ])
        #expect(ClaudePlan.todoSteps([:]).isEmpty)
    }

    @Test func kinds() {
        if case .call = kind("Bash", [:]) {} else { Issue.record("Bash is a call") }
        if case .silent = kind("TaskList", [:]) {} else { Issue.record("TaskList is silent") }
        if case .silent = kind("TaskGet", [:]) {} else { Issue.record("TaskGet is silent") }
        if case .silent = kind("TaskCreate", [:]) {} else { Issue.record("no subject") }
        if case .silent = kind("TaskUpdate", ["status": "completed"]) {} else { Issue.record("no id") }
        if case .taskUpdate(let update) = kind("TaskUpdate", ["id": "3"]) {
            #expect(update.taskId == "3")
        } else { Issue.record("id key") }
        if case .taskUpdate(let update) = kind("TaskUpdate", ["task_id": 4]) {
            #expect(update.taskId == "4")
        } else { Issue.record("task_id key") }
    }

    @Test func tasksAreCreatedUpdatedAndDeleted() throws {
        var plan = ClaudePlan()
        let task = try #require(ClaudeTask(createInput: ["subject": "A"]))
        plan.create(task, toolUseResult: ["task": ["id": 1]])
        plan.create(try #require(ClaudeTask(createInput: ["subject": "B", "activeForm": "B-ing"])), toolUseResult: nil)
        #expect(plan.tasks.map(\.id) == ["1", nil])
        plan.update(try #require(ClaudeTaskUpdate(input: ["taskId": "1", "subject": "A2", "activeForm": "A-ing", "status": "in_progress"])))
        #expect(plan.steps == [PlanStep(title: "A-ing", state: .active), PlanStep(title: "B", state: .pending)])
        plan.update(try #require(ClaudeTaskUpdate(input: ["taskId": "1"])))
        #expect(plan.tasks[0].title == "A2")
        plan.update(try #require(ClaudeTaskUpdate(input: ["taskId": "9", "status": "completed"])))
        plan.update(try #require(ClaudeTaskUpdate(input: ["taskId": "1", "status": "completed"])))
        #expect(plan.steps.first == PlanStep(title: "A2", state: .done))
        plan.update(try #require(ClaudeTaskUpdate(input: ["taskId": "1", "status": "deleted"])))
        #expect(plan.steps == [PlanStep(title: "B", state: .pending)])
    }

    @Test func taskListIsBounded() throws {
        var plan = ClaudePlan()
        let task = try #require(ClaudeTask(createInput: ["subject": "x"]))
        for _ in 0...ClaudePlan.maxSteps { plan.create(task, toolUseResult: nil) }
        #expect(plan.tasks.count == ClaudePlan.maxSteps)
    }

    @Test func titlesAreSanitized() {
        #expect(ClaudePlan.title("  a\u{202E}\nb ") == "a b")
        #expect(ClaudePlan.title("\u{200B}") == nil)
        #expect(ClaudePlan.title(1) == nil)
        #expect(ClaudePlan.title(String(repeating: "x", count: 5000))?.count == ClaudePlan.maxTitleLength)
    }

    @Test func parserIgnoresFailedAndSilentPlanResults() {
        var parser = ClaudeTranscriptParser()
        let lines: [Substring] = [
            TranscriptLine.toolUse("toolu_c", name: "TaskCreate", input: ["subject": "A"]),
            TranscriptLine.toolResult("toolu_c", isError: true),
            TranscriptLine.toolUse("toolu_u", name: "TaskUpdate", input: ["taskId": "1", "status": "completed"]),
            TranscriptLine.toolResult("toolu_u", isError: true),
            TranscriptLine.toolUse("toolu_g", name: "TaskGet", input: ["taskId": "1"]),
            TranscriptLine.toolResult("toolu_g"),
            TranscriptLine.toolUse("toolu_t", name: "TodoWrite", input: ["todos": "bad"]),
            TranscriptLine.toolResult("toolu_t"),
        ]
        let items = lines.flatMap { parser.consume(line: $0) }
        #expect(items.map(\.id) == ["plan"])
        #expect(items.first?.steps == [])
    }
}

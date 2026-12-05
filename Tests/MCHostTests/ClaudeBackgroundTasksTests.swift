import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Transcript lines shaped like Claude Code's (2026-11), trimmed to the fields that matter.
enum BackgroundLines {
    static let task = BackgroundTaskInfo(id: "b1", kind: .shell, summary: "x")

    static func json(_ object: [String: Any]) -> Substring {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return Substring(String(decoding: data, as: UTF8.self))
    }

    static func toolUse(_ id: String, name: String, input: [String: Any]) -> Substring {
        json(["type": "assistant", "message": ["role": "assistant", "content": [
            ["type": "tool_use", "id": id, "name": name, "input": input],
        ]]])
    }

    static func bash(_ id: String, command: String, background: Bool = true) -> Substring {
        toolUse(id, name: "Bash", input: [
            "command": command, "description": "Wait for CI", "run_in_background": background,
        ])
    }

    static func agent(_ id: String, description: String) -> Substring {
        toolUse(id, name: "Agent", input: [
            "description": description, "prompt": "Review it", "run_in_background": true,
        ])
    }

    static func result(_ toolUseId: String, text: String, isError: Bool = false, extra: [String: Any]?) -> Substring {
        var record: [String: Any] = ["type": "user", "message": ["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": toolUseId, "content": text, "is_error": isError] as [String: Any],
        ]]]
        if let extra { record["toolUseResult"] = extra }
        return json(record)
    }

    static func shellStarted(_ toolUseId: String, task: String) -> Substring {
        result(
            toolUseId,
            text: "Command running in background with ID: \(task). Output is being written to: /tmp/x/tasks/\(task).output.",
            extra: ["stdout": "", "stderr": "", "interrupted": false, "backgroundTaskId": task]
        )
    }

    static func agentStarted(_ toolUseId: String, agent: String) -> Substring {
        result(
            toolUseId,
            text: "Async agent launched successfully.\nagentId: \(agent) (internal ID)",
            extra: ["isAsync": true, "status": "async_launched", "agentId": agent]
        )
    }

    static func notificationText(task: String, toolUseId: String, status: String) -> String {
        "<task-notification>\n<task-id>\(task)</task-id>\n<tool-use-id>\(toolUseId)</tool-use-id>\n"
            + "<output-file>/tmp/x/tasks/\(task).output</output-file>\n<status>\(status)</status>\n"
            + "<summary>Background command \"Wait for CI\" \(status)</summary>\n</task-notification>"
    }

    static func notification(task: String, toolUseId: String = "toolu_x", status: String = "completed") -> Substring {
        json([
            "type": "user", "origin": ["kind": "task-notification"],
            "message": ["role": "user", "content": notificationText(task: task, toolUseId: toolUseId, status: status)],
        ])
    }

    static func enqueued(task: String, status: String = "completed") -> Substring {
        json([
            "type": "queue-operation", "operation": "enqueue",
            "content": notificationText(task: task, toolUseId: "toolu_x", status: status),
        ])
    }
}

@Suite struct ClaudeBackgroundTasksTests {
    typealias L = BackgroundLines

    private func tracker(_ lines: Substring...) -> ClaudeBackgroundTasks {
        var tracker = ClaudeBackgroundTasks()
        for line in lines { tracker.consume(line: line) }
        return tracker
    }

    @Test func aBackgroundShellThatStartedIsRunning() {
        let tracker = tracker(
            L.bash("toolu_1", command: "gh run watch 46160570800 --exit-status"),
            L.shellStarted("toolu_1", task: "bixb61na7")
        )
        #expect(tracker.tasks == [BackgroundTaskInfo(id: "bixb61na7", kind: .shell, summary: "gh run watch 46160570800 --exit-status")])
    }

    @Test func aStartWithoutItsResultIsNotYetRunning() {
        #expect(tracker(L.bash("toolu_1", command: "sleep 9")).tasks == nil)
    }

    @Test func aForegroundCommandIsNeverTracked() {
        let tracker = tracker(
            L.bash("toolu_1", command: "ls", background: false),
            L.shellStarted("toolu_1", task: "b1")
        )
        #expect(tracker.tasks == nil)
    }

    @Test func aFailedStartIsNotRunning() {
        let tracker = tracker(
            L.bash("toolu_1", command: "rm -rf /"),
            L.result("toolu_1", text: "Permission denied", isError: true, extra: ["backgroundTaskId": "b1"])
        )
        #expect(tracker.tasks == nil)
    }

    @Test func theIdIsReadFromTheTextWhenTheResultHasNoFields() {
        let tracker = tracker(
            L.bash("toolu_1", command: "make"),
            L.result("toolu_1", text: "Command running in background with ID: bq7. Output is being written to: x", extra: nil)
        )
        #expect(tracker.tasks?.map(\.id) == ["bq7"])
        let agent = self.tracker(
            L.agent("toolu_2", description: "Review"),
            L.result("toolu_2", text: "Async agent launched successfully.\nagentId: a361 (internal ID)", extra: nil)
        )
        #expect(agent.tasks?.map(\.id) == ["a361"])
        let neither = self.tracker(L.bash("toolu_3", command: "make"), L.result("toolu_3", text: "done", extra: nil))
        #expect(neither.tasks == nil)
        #expect(BackgroundNotification.startedId(in: "in background with ID: . agentId: a9") == "a9")
    }

    @Test func aBackgroundAgentIsTracked() {
        let tracker = tracker(L.agent("toolu_9", description: "Fable review of design"), L.agentStarted("toolu_9", agent: "a36171d1"))
        #expect(tracker.tasks == [BackgroundTaskInfo(id: "a36171d1", kind: .agent, summary: "Fable review of design")])
    }

    @Test func anotherToolInTheBackgroundIsOfUnknownKind() {
        let tracker = tracker(
            L.toolUse("toolu_4", name: "Monitor", input: ["command": "tail -f log", "run_in_background": true]),
            L.shellStarted("toolu_4", task: "m1")
        )
        #expect(tracker.tasks == [BackgroundTaskInfo(id: "m1", kind: .unknown, summary: "tail -f log")])
    }

    @Test func completionEndsTheTask() {
        let tracker = tracker(
            L.bash("toolu_1", command: "gh run watch 1"),
            L.shellStarted("toolu_1", task: "b1"),
            L.bash("toolu_2", command: "npm run dev"),
            L.shellStarted("toolu_2", task: "b2"),
            L.notification(task: "b1")
        )
        #expect(tracker.tasks?.map(\.id) == ["b2"])
    }

    @Test func theQueuedNotificationAlreadyEndsTheTask() {
        let tracker = tracker(L.bash("toolu_1", command: "x"), L.shellStarted("toolu_1", task: "b1"), L.enqueued(task: "b1"))
        #expect(tracker.tasks == nil)
    }

    /// A quick command can finish before its start result is written (seen live: the
    /// queued notification came 16 lines before the result).
    @Test func aNotificationBeforeTheStartResultStillEndsTheTask() {
        let tracker = tracker(L.bash("toolu_1", command: "x"), L.enqueued(task: "b1"), L.shellStarted("toolu_1", task: "b1"))
        #expect(tracker.tasks == nil)
    }

    @Test func failureAndKillEndTheTask() {
        for status in ["failed", "killed", "stopped", "something-new"] {
            let tracker = tracker(L.bash("toolu_1", command: "x"), L.shellStarted("toolu_1", task: "b1"), L.notification(task: "b1", status: status))
            #expect(tracker.tasks == nil, "status \(status)")
        }
    }

    @Test func stoppingATaskEndsIt() {
        for (name, key) in [("TaskStop", "task_id"), ("KillShell", "shell_id")] {
            let tracker = tracker(
                L.bash("toolu_1", command: "npm run dev"),
                L.shellStarted("toolu_1", task: "b1"),
                L.toolUse("toolu_k", name: name, input: [key: "b1"]),
                L.result("toolu_k", text: "Successfully stopped task: b1", extra: ["task_id": "b1"])
            )
            #expect(tracker.tasks == nil, "\(name)")
        }
    }

    @Test func aFailedStopKeepsTheTask() {
        let tracker = tracker(
            L.bash("toolu_1", command: "npm run dev"),
            L.shellStarted("toolu_1", task: "b1"),
            L.toolUse("toolu_k", name: "TaskStop", input: ["task_id": "b1"]),
            L.result("toolu_k", text: "No such task", isError: true, extra: nil)
        )
        #expect(tracker.tasks?.map(\.id) == ["b1"])
    }

    @Test func anUnknownIdChangesNothing() {
        let tracker = tracker(
            L.bash("toolu_1", command: "x"),
            L.shellStarted("toolu_1", task: "b1"),
            L.notification(task: "zz9"),
            L.toolUse("toolu_k", name: "TaskStop", input: ["task_id": "zz9"]),
            L.result("toolu_k", text: "stopped", extra: nil),
            L.result("toolu_unknown", text: "Command running in background with ID: b7.", extra: ["backgroundTaskId": "b7"])
        )
        #expect(tracker.tasks?.map(\.id) == ["b1"])
    }

    @Test func notificationTextInsideAToolResultIsNotANotification() {
        // Reading a transcript (or a log) shows notifications' text without being one.
        let quoted = L.result("toolu_r", text: L.notificationText(task: "b1", toolUseId: "toolu_1", status: "completed"), extra: nil)
        let tracker = tracker(L.bash("toolu_1", command: "x"), L.shellStarted("toolu_1", task: "b1"), quoted)
        #expect(tracker.tasks?.map(\.id) == ["b1"])
    }

    @Test func aRepeatedStartOrResultCountsOnce() {
        let tracker = tracker(
            L.bash("toolu_1", command: "x"),
            L.bash("toolu_1", command: "cd /p && x"),
            L.shellStarted("toolu_1", task: "b1"),
            L.shellStarted("toolu_1", task: "b1")
        )
        #expect(tracker.tasks == [BackgroundTaskInfo(id: "b1", kind: .shell, summary: "cd /p && x")])
    }

    @Test func resetForgetsEverything() {
        var tracker = tracker(L.bash("toolu_1", command: "x"), L.shellStarted("toolu_1", task: "b1"), L.bash("toolu_2", command: "y"))
        tracker.reset()
        tracker.consume(line: L.shellStarted("toolu_2", task: "b2"))
        #expect(tracker.tasks == nil)
    }

    @Test func pastTheBoundTheCountIsUnknown() {
        var tracker = ClaudeBackgroundTasks()
        for index in 0...BackgroundTaskInfo.maxTasks {
            tracker.consume(line: L.bash("toolu_\(index)", command: "sleep \(index)"))
            tracker.consume(line: L.shellStarted("toolu_\(index)", task: "b\(index)"))
        }
        #expect(tracker.tasks == nil)
        #expect(tracker.isUncertain)
        tracker.consume(line: L.notification(task: "b0"))
        #expect(tracker.tasks == nil)
        tracker.reset()
        #expect(!tracker.isUncertain)
    }

    @Test func pendingStartsAreBounded() {
        var tracker = ClaudeBackgroundTasks()
        for index in 0..<(ClaudeBackgroundTasks.maxPending + 5) {
            tracker.consume(line: L.bash("toolu_\(index)", command: "sleep \(index)"))
            tracker.consume(line: L.toolUse("toolu_k\(index)", name: "TaskStop", input: ["task_id": "b\(index)"]))
        }
        #expect(tracker.pendingCount <= 2 * ClaudeBackgroundTasks.maxPending)
        // The oldest start was forgotten, the newest is still matched.
        tracker.consume(line: L.shellStarted("toolu_0", task: "b0"))
        let last = ClaudeBackgroundTasks.maxPending + 4
        tracker.consume(line: L.shellStarted("toolu_\(last)", task: "b\(last)"))
        #expect(tracker.tasks?.map(\.id) == ["b\(last)"])
    }

    @Test func oneRecordWithSeveralResultsReadsEachFromItsText() {
        let both = L.json(["type": "user", "toolUseResult": ["backgroundTaskId": "wrong"], "message": ["content": [
            ["type": "tool_result", "tool_use_id": "toolu_1", "content": "Command running in background with ID: b1."],
            ["type": "tool_result", "tool_use_id": "toolu_2", "content": [["type": "text", "text": "agentId: a2 (internal)"]]] as [String: Any],
        ]]])
        let tracker = tracker(L.bash("toolu_1", command: "x"), L.agent("toolu_2", description: "Review"), both)
        #expect(tracker.tasks?.map(\.id) == ["b1", "a2"])
    }

    @Test func anAgentWithoutADescriptionIsNamedByItsTool() {
        let tracker = tracker(L.toolUse("toolu_1", name: "Task", input: ["run_in_background": true]), L.agentStarted("toolu_1", agent: "a1"))
        #expect(tracker.tasks == [BackgroundTaskInfo(id: "a1", kind: .agent, summary: "Task")])
    }

    @Test func summariesAreSanitizedAndShort() {
        let long = "echo \u{1B}]0;pwned\u{07}" + String(repeating: "a", count: 500) + "\nsecond line"
        let tracker = tracker(L.bash("toolu_1", command: long), L.shellStarted("toolu_1", task: "b1"))
        let summary = tracker.tasks?.first?.summary ?? ""
        #expect(!summary.contains("\u{1B}"))
        #expect(!summary.contains("\n"))
        #expect(summary.count <= ClaudeBackgroundTasks.maxSummaryLength)
    }

    @Test func malformedAndUnrelatedLinesAreIgnored() {
        let tracker = tracker(
            "not json run_in_background",
            "{\"type\":\"assistant\",\"message\":{\"content\":\"run_in_background\"}}",
            L.toolUse("bad id with spaces", name: "Bash", input: ["command": "x", "run_in_background": true]),
            L.result("bad id with spaces", text: "x", extra: ["backgroundTaskId": "b1"]),
            L.json(["type": "user", "message": ["content": "<task-notification>no id</task-notification>"]]),
            L.json(["type": "queue-operation", "operation": "remove", "content": 7]),
            L.json(["type": "summary", "summary": "task-notification"]),
            L.json(["type": "assistant", "message": ["content": [
                ["type": "text", "text": "run_in_background"], ["type": "tool_use", "id": "toolu_n", "name": "Bash"],
            ]]]),
            L.json(["type": "user", "message": ["content": [
                ["type": "tool_result", "tool_use_id": 7, "content": "run_in_background"] as [String: Any],
            ]]])
        )
        #expect(tracker.tasks == nil)
    }
}

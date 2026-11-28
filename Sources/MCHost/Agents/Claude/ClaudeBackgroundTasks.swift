import Foundation
import MCProtocol

/// Follows what a Claude session runs in the background, from its transcript.
///
/// A task starts with a `tool_use` whose input has `run_in_background: true` and a
/// `tool_result` for it that names the task (`toolUseResult.backgroundTaskId` for a shell,
/// `agentId` with status `async_launched` for an agent; the result's text when those
/// fields are missing). It ends with a `<task-notification>` naming its task id (whatever
/// its status: completed, failed, killed…), queued or delivered, or with a successful
/// `TaskStop`/`KillShell` for it; an end can come before the start's result. Notification text inside a tool result (a transcript
/// someone read) is not a notification.
///
/// Bounded: at most `BackgroundTaskInfo.maxTasks` running (more makes the count unknown until
/// `reset`) and `maxPending` unanswered starts and stops of each kind (the oldest go).
/// Uncertain means none is reported: a stale count is worse than no count.
struct ClaudeBackgroundTasks {
    static let maxPending = 64
    static let maxSummaryLength = 160
    static let shellTools: Set<String> = ["Bash"]
    static let agentTools: Set<String> = ["Agent", "Task"]
    static let stopTools: [String: [String]] = ["TaskStop": ["task_id", "shell_id"], "KillShell": ["shell_id", "task_id"]]
    /// A line can only matter when it contains one of these (or an id awaiting its result).
    private static let markers = ["run_in_background", "task-notification", "\"TaskStop\"", "\"KillShell\""]

    private struct Start {
        let kind: BackgroundTaskInfo.Kind
        let summary: String
    }

    private var running: [BackgroundTaskInfo] = []
    private var starts = BoundedMap<Start>(limit: maxPending)
    private var stops = BoundedMap<String>(limit: maxPending)
    /// Tasks heard ending, kept for a start result written after the end (a quick command).
    private var ended = BoundedMap<Bool>(limit: maxPending)
    /// More ran at once than the bound: which still run is no longer known.
    private(set) var isUncertain = false

    /// The running tasks, oldest first; `nil` when there are none or the count is unknown.
    var tasks: [BackgroundTaskInfo]? {
        isUncertain || running.isEmpty ? nil : running
    }

    var pendingCount: Int { starts.count + stops.count }

    mutating func reset() {
        self = ClaudeBackgroundTasks()
    }

    mutating func consume(line: Substring) {
        guard mayMatter(line), let record = ClaudeJSON.object(from: line) else { return }
        switch record["type"] as? String {
        case "assistant":
            noteToolUses(in: record)
        case "user":
            if let text = Self.notificationText(of: record) {
                ended(BackgroundNotification.taskId(in: text))
            } else {
                noteToolResults(in: record)
            }
        case "queue-operation":
            if record["operation"] as? String == "enqueue", let text = record["content"] as? String {
                ended(BackgroundNotification.taskId(in: text))
            }
        default:
            break
        }
    }

    private func mayMatter(_ line: Substring) -> Bool {
        Self.markers.contains { line.contains($0) }
            || starts.keys.contains { line.contains($0) }
            || stops.keys.contains { line.contains($0) }
    }

    // MARK: Starts and stops

    private mutating func noteToolUses(in record: ClaudeJSON.Object) {
        let message = record["message"] as? ClaudeJSON.Object
        for case let block as ClaudeJSON.Object in ClaudeJSON.blocks(message?["content"]) where block["type"] as? String == "tool_use" {
            guard let id = ClaudeJSON.identifier(block["id"]), let name = block["name"] as? String else { continue }
            let input = block["input"] as? ClaudeJSON.Object ?? [:]
            if ClaudeJSON.isTrue(input["run_in_background"]) {
                starts.set(id, Start(kind: Self.kind(of: name), summary: Self.summary(name: name, input: input)))
            } else if let keys = Self.stopTools[name], let task = keys.lazy.compactMap({ ClaudeJSON.identifier(input[$0]) }).first {
                stops.set(id, task)
            }
        }
    }

    private mutating func noteToolResults(in record: ClaudeJSON.Object) {
        let message = record["message"] as? ClaudeJSON.Object
        let results = ClaudeJSON.blocks(message?["content"]).compactMap { $0 as? ClaudeJSON.Object }
            .filter { $0["type"] as? String == "tool_result" }
        // The record's `toolUseResult` describes its result only when it has just one.
        let fields = results.count == 1 ? record["toolUseResult"] as? ClaudeJSON.Object : nil
        for block in results {
            guard let toolUseId = ClaudeJSON.identifier(block["tool_use_id"]) else { continue }
            let failed = ClaudeJSON.isTrue(block["is_error"])
            if let start = starts.remove(toolUseId), !failed,
               let task = Self.startedTaskId(fields: fields, text: Self.text(of: block["content"])) {
                started(BackgroundTaskInfo(id: task, kind: start.kind, summary: start.summary))
            }
            if let task = stops.remove(toolUseId), !failed {
                ended(task)
            }
        }
    }

    private mutating func started(_ task: BackgroundTaskInfo) {
        guard ended.remove(task.id) == nil, !running.contains(where: { $0.id == task.id }) else { return }
        guard running.count < BackgroundTaskInfo.maxTasks else {
            isUncertain = true
            return
        }
        running.append(task)
    }

    private mutating func ended(_ taskId: String?) {
        guard let taskId else { return }
        running.removeAll { $0.id == taskId }
        ended.set(taskId, true)
    }

    // MARK: Reading records

    /// A notification Claude Code delivered as the user's message: a plain string content
    /// (a tool result's content is a block list) or a record marked as one.
    private static func notificationText(of record: ClaudeJSON.Object) -> String? {
        let message = record["message"] as? ClaudeJSON.Object
        guard let text = message?["content"] as? String, text.contains("<task-notification>") else { return nil }
        return text
    }

    private static func startedTaskId(fields: ClaudeJSON.Object?, text: String) -> String? {
        if let shell = ClaudeJSON.identifier(fields?["backgroundTaskId"]) { return shell }
        if fields?["status"] as? String == "async_launched", let agent = ClaudeJSON.identifier(fields?["agentId"]) {
            return agent
        }
        return BackgroundNotification.startedId(in: text)
    }

    private static func text(of content: Any?) -> String {
        ClaudeJSON.blocks(content).compactMap { ($0 as? ClaudeJSON.Object)?["text"] as? String }.joined(separator: "\n")
    }

    private static func kind(of tool: String) -> BackgroundTaskInfo.Kind {
        if shellTools.contains(tool) { return .shell }
        return agentTools.contains(tool) ? .agent : .unknown
    }

    /// The command for a shell (what the terminal shows), the description for an agent.
    private static func summary(name: String, input: ClaudeJSON.Object) -> String {
        let raw = input[agentTools.contains(name) ? "description" : "command"] as? String
        return TextSanitizer.plain(raw ?? name, maxLength: maxSummaryLength)
    }
}

/// The ids in Claude Code's background-task texts.
enum BackgroundNotification {
    /// `<task-id>…</task-id>` of a `<task-notification>`.
    static func taskId(in text: String) -> String? {
        guard let start = text.range(of: "<task-id>"),
              let end = text.range(of: "</task-id>", range: start.upperBound..<text.endIndex)
        else { return nil }
        return ClaudeJSON.identifier(String(text[start.upperBound..<end.lowerBound]))
    }

    /// The id a start result names: "…in background with ID: <id>." or "agentId: <id>".
    static func startedId(in text: String) -> String? {
        for marker in ["in background with ID: ", "agentId: "] {
            guard let range = text.range(of: marker) else { continue }
            let id = text[range.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
            if let valid = ClaudeJSON.identifier(String(id)) { return valid }
        }
        return nil
    }
}

/// A small insertion-ordered map that forgets its oldest entry past `limit`.
struct BoundedMap<Value> {
    let limit: Int
    private(set) var keys: [String] = []
    private var values: [String: Value] = [:]

    init(limit: Int) {
        self.limit = limit
    }

    var count: Int { keys.count }

    mutating func set(_ key: String, _ value: Value) {
        if values.updateValue(value, forKey: key) == nil {
            keys.append(key)
        }
        if keys.count > limit {
            values[keys.removeFirst()] = nil
        }
    }

    mutating func remove(_ key: String) -> Value? {
        guard let value = values.removeValue(forKey: key) else { return nil }
        keys.removeAll { $0 == key }
        return value
    }
}

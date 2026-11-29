import Foundation
import MCProtocol

/// What the mapper heard of one task (`task_started`, `task_progress`): when it started on
/// the host's clock, the tool call that launched it, and the tokens it used so far.
struct ClaudeTaskMeta: Sendable, Equatable {
    let startedAt: Date
    var toolUseId: String?
    var tokens: Int?
}

/// A subagent's tokens and a background task's start (U12).
///
/// - `task_started` names a task's launching call (`tool_use_id`); the host's clock dates it.
/// - `task_progress` carries `usage.total_tokens`. A background task listed now shows it on
///   its entry; a subagent call still waiting for its result (an `Agent`/`Task` call) shows it
///   on its row.
/// - The call's result carries `tool_use_result.totalTokens`, its final count.
///
/// The counts are the agent's: a count that is not a whole number from 0 to `TokenCount.max`
/// is no count. Each task is remembered once, at most `maxTrackedTasks` (the oldest go).
extension ClaudeEventMapper {
    /// The tools that start a subagent.
    static let subagentTools: Set<String> = ["Agent", "Task"]

    /// How many tasks are remembered now.
    var trackedTasks: Int { tasksSeen.count }

    /// The listed tasks, each with the start the host first heard of and the call and tokens
    /// it knows. A task listed before any start is dated `now`, once.
    mutating func dated(_ listed: [BackgroundTaskInfo], at now: Date) -> [BackgroundTaskInfo] {
        listed.map { task in
            let meta = tasksSeen.value(task.id) ?? ClaudeTaskMeta(startedAt: now, toolUseId: task.toolUseId, tokens: nil)
            if tasksSeen.value(task.id) == nil { tasksSeen.set(task.id, meta) }
            return BackgroundTaskInfo(
                id: task.id, kind: task.kind, summary: task.summary, startedAt: meta.startedAt,
                toolUseId: task.toolUseId ?? meta.toolUseId, tokens: meta.tokens)
        }
    }

    /// `task_started`: remembered, nothing shown. A task heard of before keeps its start and call.
    mutating func taskStarted(_ body: JSONValue, at now: Date) -> [AgentEvent] {
        guard let id = ClaudeWireRead.identifier(body["task_id"]) else { return [] }
        let known = tasksSeen.value(id)
        let call = known?.toolUseId ?? ClaudeWireRead.identifier(body["tool_use_id"])
        tasksSeen.set(id, ClaudeTaskMeta(startedAt: known?.startedAt ?? now, toolUseId: call, tokens: known?.tokens))
        return []
    }

    /// `task_progress`: the task's tokens, on its background entry and its subagent's call.
    /// Only a task that was started or listed is counted. Nothing when the count is unreadable
    /// or unchanged. The background list goes out at most once per `tokenReportInterval`;
    /// a change inside it is held (`heldTokens`).
    mutating func taskProgressed(_ body: JSONValue, at now: Date) -> [AgentEvent] {
        guard let id = ClaudeWireRead.identifier(body["task_id"]), var meta = tasksSeen.value(id),
              let tokens = ClaudeWireRead.number(body["usage"]?["total_tokens"]).flatMap(TokenCount.valid(number:))
        else { return [] }
        meta.toolUseId = meta.toolUseId ?? ClaudeWireRead.identifier(body["tool_use_id"])
        let changed = meta.tokens != tokens
        meta.tokens = tokens
        tasksSeen.set(id, meta)
        guard changed else { return [] }
        var events: [AgentEvent] = []
        if let index = background.firstIndex(where: { $0.id == id }) {
            background[index] = background[index].with(tokens: tokens)
            tokensHeld = true
        }
        if let callId = meta.toolUseId, var call = calls.value(callId), call.isSubagent {
            call.tokens = tokens
            calls.set(callId, call)
            events.append(call.item(id: callId, status: .running))
        }
        return events
    }

    /// The held background list, once `tokenReportInterval` has passed since the last token
    /// report; nothing when `events` already told the list (it carries the counts).
    mutating func heldTokens(after events: [AgentEvent], at now: Date) -> [AgentEvent] {
        guard tokensHeld else { return [] }
        if events.contains(where: { if case .background = $0 { true } else { false } }) {
            tokensHeld = false
            return []
        }
        if let last = lastTokenReport, now.timeIntervalSince(last) < Self.tokenReportInterval { return [] }
        tokensHeld = false
        lastTokenReport = now
        return [.background(background)]
    }

    /// A subagent call's final count, from its result's `totalTokens`; nil for another tool.
    static func resultTokens(of call: PendingCall, fields: Any?) -> Int? {
        guard call.isSubagent, let total = (fields as? ClaudeJSON.Object)?["totalTokens"] as? NSNumber,
              CFGetTypeID(total) != CFBooleanGetTypeID()
        else { return nil }
        return TokenCount.valid(number: total.doubleValue)
    }
}

extension ClaudeTaskMeta {
    init(startedAt: Date) {
        self.init(startedAt: startedAt, toolUseId: nil, tokens: nil)
    }
}

extension PendingCall {
    /// A call that starts a subagent (`Agent`, `Task`); such a call is always shown as a row
    /// (`ClaudeToolKind.of` reads it as `.call`).
    var isSubagent: Bool {
        ClaudeEventMapper.subagentTools.contains(rawName)
    }
}

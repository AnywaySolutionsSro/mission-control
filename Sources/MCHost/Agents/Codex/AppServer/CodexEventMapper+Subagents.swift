import Foundation
import MCProtocol

/// A subagent Codex spawned: its `spawnAgent` call as last shown, and when that call started.
struct CodexSpawn: Sendable {
    let callId: String
    let at: Date
    var call: ToolCall
}

/// Codex's collab calls (U12). Only `spawnAgent` starts a subagent; once its call names the
/// new thread (`receiverThreadIds`), that thread's `thread/tokenUsage/updated` shows its total
/// (`tokenUsage.total.totalTokens`) on the call. At most `maxSpawnedAgents` threads are
/// remembered (the oldest go); a count that is not a whole number from 0 to `TokenCount.max`
/// is no count.
extension CodexEventMapper {
    /// A collab call's row. A spawn keeps the count its subagent already reported.
    mutating func collab(_ item: CodexCollabAgentCall, final: Bool, at now: Date) -> [AgentEvent] {
        var call = Self.call(item, final: final)
        guard item.tool == Self.spawnTool, let thread = item.receiverThreadIds.first, Self.isItemId(item.id) else {
            return tool(call, at: now)
        }
        // A thread named again by another call starts that call's count afresh.
        let known = spawned.value(thread).flatMap { $0.callId == item.id ? $0 : nil }
        call = call.with(tokens: known?.call.tokens)
        let at = known?.at ?? running.value(item.id)?.at ?? now
        spawned.set(thread, CodexSpawn(callId: item.id, at: at, call: call))
        return tool(call, at: now)
    }

    /// Another thread's usage: when it is a subagent this session spawned, its spawn call
    /// shows the new total. Anything else says nothing.
    mutating func subagentTokens(_ params: JSONValue) -> [AgentEvent] {
        guard let thread = WireField.id(params, "threadId"), var spawn = spawned.value(thread),
              case .number(let total)? = params["tokenUsage"]?["total"]?["totalTokens"],
              let tokens = TokenCount.valid(number: total), tokens != spawn.call.tokens
        else { return [] }
        spawn.call = spawn.call.with(tokens: tokens)
        spawned.set(thread, spawn)
        running.update(spawn.callId) { $0.call = spawn.call }
        return show(spawn.callId, .tool, .toolCall(spawn.call), final: spawn.call.status != .running, at: spawn.at)
    }
}

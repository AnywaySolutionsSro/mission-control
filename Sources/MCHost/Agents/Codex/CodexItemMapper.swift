import Foundation
import MCProtocol

/// What a typed item needs from its record: the stable id, the time, and the elapsed time
/// between `started_at_ms` and `completed_at_ms` when both are given.
struct CodexItemContext {
    let id: String
    let at: Date
    let elapsedMs: Int?
}

/// Maps one `item_completed.item` to timeline items. Reasoning, compaction, image views
/// and unknown item types map to nothing.
enum CodexItemMapper {
    static func items(for item: CodexItem, context: CodexItemContext) -> [TimelineItem] {
        switch item.type {
        case "UserMessage":
            return message(joined(item.content), context: context, maxBytes: CodexText.userBytes) {
                .userMessage(text: $0)
            }
        case "AgentMessage":
            return message(joined(item.content), context: context, maxBytes: CodexText.assistantBytes) {
                .assistantText(text: $0)
            }
        case "CommandExecution":
            return [tool(command(item, context: context), context: context)]
        case "FileChange":
            return CodexFileChangeMapper.items(for: item, context: context)
        case "McpToolCall":
            return [tool(mcp(item, context: context), context: context)]
        case "WebSearch":
            return [tool(webSearch(item, context: context), context: context)]
        case "Extension" where item.kind == "web.search":
            return [tool(webSearch(item, context: context), context: context)]
        default:
            return []
        }
    }

    /// A text item, or nothing when no visible text is left after cleaning.
    static func message(
        _ text: String,
        context: CodexItemContext,
        maxBytes: Int,
        kind: (String) -> TimelineItem.Kind
    ) -> [TimelineItem] {
        guard let bounded = CodexText.optionalBlock(text, maxBytes: maxBytes) else { return [] }
        return [TimelineItem(id: context.id, at: context.at, kind: kind(bounded))]
    }

    /// Codex writes only completed items; anything not marked as failed succeeded.
    static func status(_ value: String?) -> ToolCall.Status {
        switch value {
        case "failed", "declined", "error": return .failed
        default: return .succeeded
        }
    }

    private static func tool(_ call: ToolCall, context: CodexItemContext) -> TimelineItem {
        TimelineItem(id: context.id, at: context.at, kind: .toolCall(call))
    }

    private static func joined(_ parts: [CodexContentPart]?) -> String {
        (parts ?? []).compactMap(\.text).joined(separator: "\n")
    }

    private static func command(_ item: CodexItem, context: CodexItemContext) -> ToolCall {
        let command = commandText(item.command)
        let summary = CodexText.line(command.text)
        let status = item.exitCode.map { $0 == 0 ? ToolCall.Status.succeeded : .failed } ?? status(item.status)
        return ToolCall(
            toolUseId: context.id,
            name: "Shell",
            summary: summary.isEmpty ? "command" : summary,
            detail: CodexText.optionalBlock(item.aggregatedOutput, maxBytes: CodexText.detailBytes),
            status: status,
            durationMs: CodexTime.milliseconds(item.duration) ?? context.elapsedMs,
            summaryIsWhole: command.exact && CommandSummary.isWhole(command.text, summary: summary)
        )
    }

    /// `["/bin/zsh", "-lc", "<cmd>"]` → `<cmd>`; other arrays joined by spaces; a string as is.
    /// `exact` is false for joined words: their quoting is lost, so they are not the command.
    private static func commandText(_ command: JSONValue?) -> (text: String, exact: Bool) {
        switch command {
        case .string(let text):
            return (text, true)
        case .array(let parts):
            let words = parts.compactMap(\.stringValue)
            if words.count >= 3, ["-lc", "-c"].contains(words[words.count - 2]) {
                return (words[words.count - 1], true)
            }
            return (words.joined(separator: " "), false)
        default:
            return ("", false)
        }
    }

    private static func mcp(_ item: CodexItem, context: CodexItemContext) -> ToolCall {
        let server = CodexText.line(item.server ?? "", maxLength: CodexText.nameLength)
        let tool = CodexText.line(item.tool ?? "", maxLength: CodexText.nameLength)
        let arguments = CodexText.line(item.arguments.map(CodexJSON.compact) ?? "")
        let result = CodexJSON.mcpResult(item.result)
        return ToolCall(
            toolUseId: context.id,
            name: "\(server.isEmpty ? "mcp" : server) · \(tool.isEmpty ? "tool" : tool)",
            summary: arguments.isEmpty ? (tool.isEmpty ? "tool" : tool) : arguments,
            detail: CodexText.optionalBlock(result.text, maxBytes: CodexText.detailBytes),
            status: result.isError ? .failed : status(item.status),
            durationMs: CodexTime.milliseconds(item.duration) ?? context.elapsedMs
        )
    }

    private static func webSearch(_ item: CodexItem, context: CodexItemContext) -> ToolCall {
        let query = CodexText.line(item.query ?? item.action?["query"]?.stringValue ?? "")
        return ToolCall(
            toolUseId: context.id,
            name: "WebSearch",
            summary: query.isEmpty ? "web search" : query,
            detail: CodexText.optionalBlock(CodexJSON.searchResults(item.results), maxBytes: CodexText.detailBytes),
            status: status(item.status),
            durationMs: context.elapsedMs
        )
    }
}

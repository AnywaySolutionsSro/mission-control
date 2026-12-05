import Foundation
import MCProtocol
@testable import MCHost

/// Synthetic Claude Code transcripts in `Tests/MCHostTests/Fixtures`, read by path.
enum TranscriptFixtures {
    static func lines(_ name: String) throws -> [Substring] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/claude-transcript-\(name).jsonl")
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n", omittingEmptySubsequences: false)
    }

    /// Every item the parser emitted for the fixture, in order.
    static func items(_ name: String) throws -> [TimelineItem] {
        var parser = ClaudeTranscriptParser()
        return try lines(name).flatMap { parser.consume(line: $0) }
    }

    /// The fixture as `ClaudeHistory` reads it: the parser's items with assistant text named
    /// as the live stream names it (`ClaudeHistory.StreamTextIds`), after replacements.
    static func history(_ name: String) throws -> [TimelineItem] {
        var parser = ClaudeTranscriptParser()
        var names = ClaudeHistory.StreamTextIds()
        return timeline(try lines(name).flatMap { line in
            let message = ClaudeHistory.assistantMessageId(line)
            return parser.consume(line: line).map { names.named($0, message: message) }
        })
    }

    /// The timeline after replacements: the last item for each id, in first-seen order.
    static func timeline(_ items: [TimelineItem]) -> [TimelineItem] {
        var order: [String] = []
        var latest: [String: TimelineItem] = [:]
        for item in items {
            if latest[item.id] == nil { order.append(item.id) }
            latest[item.id] = item
        }
        return order.compactMap { latest[$0] }
    }
}

extension TimelineItem {
    var toolCall: ToolCall? {
        guard case .toolCall(let call) = kind else { return nil }
        return call
    }

    var text: String? {
        switch kind {
        case .userMessage(let text), .assistantText(let text): return text
        default: return nil
        }
    }

    var steps: [PlanStep]? {
        guard case .plan(let steps) = kind else { return nil }
        return steps
    }
}

/// Builds one transcript line for focused tests.
enum TranscriptLine {
    static let at = "2026-11-28T10:00:00.000Z"

    static func json(_ object: [String: Any]) -> Substring {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return Substring(String(decoding: data, as: UTF8.self))
    }

    static func record(_ type: String, uuid: String = "r-1", at: String = at, content: Any, extra: [String: Any] = [:]) -> Substring {
        var object: [String: Any] = [
            "type": type, "uuid": uuid, "timestamp": at, "isSidechain": false,
            "message": ["role": type, "content": content],
        ]
        object.merge(extra) { _, new in new }
        return json(object)
    }

    static func toolUse(_ id: String, name: String, input: Any = [String: Any](), uuid: String = "a-1", at: String = at) -> Substring {
        record("assistant", uuid: uuid, at: at, content: [["type": "tool_use", "id": id, "name": name, "input": input]])
    }

    static func toolResult(
        _ id: String, content: Any = "ok", isError: Any? = nil, toolUseResult: Any? = nil,
        uuid: String = "u-r", at: String = at
    ) -> Substring {
        var block: [String: Any] = ["type": "tool_result", "tool_use_id": id, "content": content]
        if let isError { block["is_error"] = isError }
        var extra: [String: Any] = [:]
        if let toolUseResult { extra["toolUseResult"] = toolUseResult }
        return record("user", uuid: uuid, at: at, content: [block], extra: extra)
    }
}

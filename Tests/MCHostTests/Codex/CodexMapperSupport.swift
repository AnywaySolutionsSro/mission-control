import Foundation
import MCProtocol
@testable import MCHost

/// What the Codex mapper tests share: fixed times, notification builders and a mapper that
/// is already inside a turn.
enum CodexMapping {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    static let t1 = t0.addingTimeInterval(1)
    static let thread = "01a223fb-0000-7000-8000-000000000001"
    static let crashed = AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "")

    static func notification(_ method: String, _ params: JSONValue) -> JSONRPCMessage {
        .notification(method: method, params: params)
    }

    static func started(_ item: JSONValue) -> JSONRPCMessage {
        notification("item/started", ["item": item, "threadId": "thr-1", "turnId": "t1"])
    }

    static func completed(_ item: JSONValue) -> JSONRPCMessage {
        notification("item/completed", ["item": item, "threadId": "thr-1", "turnId": "t1"])
    }

    static func command(_ id: String, status: String = "inProgress", _ more: [String: JSONValue] = [:]) -> JSONValue {
        .object(["type": "commandExecution", "id": .string(id), "command": "/bin/zsh -lc 'sleep 60'", "status": .string(status)]
            .merging(more) { _, new in new })
    }

    /// Every event the fixture's lines map to, in order.
    static func feed(_ name: String, into mapper: inout CodexEventMapper, at now: Date = t0) throws -> [AgentEvent] {
        var events: [AgentEvent] = []
        for message in try CodexFixture.messages(name) {
            events += mapper.map(message, at: now)
        }
        return events
    }

    /// A mapper in turn `t1`.
    static func mapperInTurn() -> CodexEventMapper {
        var mapper = CodexEventMapper(sessionId: "s1")
        _ = mapper.map(notification("turn/started", ["threadId": "thr-1", "turn": ["id": "t1", "status": "inProgress"]]), at: t0)
        return mapper
    }

    /// A mapper in turn `t1` whose command `id` started and never completed.
    static func mapperWithRunningCommand(_ id: String) -> CodexEventMapper {
        var mapper = mapperInTurn()
        _ = mapper.map(started(command(id)), at: t0)
        return mapper
    }
}

extension AgentEvent {
    var codexItem: TimelineItem? {
        guard case .item(let item) = self else { return nil }
        return item
    }

    var codexToolCall: ToolCall? {
        codexItem?.toolCall
    }

    var codexApproval: ApprovalRequest? {
        guard case .approval(let request) = self else { return nil }
        return request
    }
}

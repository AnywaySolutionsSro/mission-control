import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// What the mapper tests share: lines written as the CLI writes them, decoded by C1's codec.
enum MapperHarness {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    static let t1 = t0 + 2
    static let ours = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    static let alsoOurs = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    static let conversation = "00000000-0000-4000-8000-000000000001"
    static let hostile = #"\u001b[31mred\u202etxt"#
    static let cleaned = "redtxt"
    static let crashed = AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "boom")

    static func mapper() -> ClaudeEventMapper {
        ClaudeEventMapper(sessionId: "s1") { $0 == ours || $0 == alsoOurs }
    }

    /// A mapper inside a turn that began with a `system/init` in `/ws`.
    static func runningMapper() -> ClaudeEventMapper {
        var mapper = mapper()
        _ = mapper.map(initLine(), at: t0)
        return mapper
    }

    static func line(_ json: String) -> ClaudeInbound {
        ClaudeInbound.decode(Data(json.utf8)) ?? .unknown(type: "undecodable")
    }

    static func initLine(
        model: String = "claude-haiku-5-5", cwd: String = "/ws", key: String? = "none", mode: String = "default",
        servers: String = "[]"
    ) -> ClaudeInbound {
        let source = key.map { #","apiKeySource":"\#($0)""# } ?? ""
        return line(
            #"{"type":"system","subtype":"init","session_id":"\#(conversation)","model":"\#(model)","#
                + #""permissionMode":"\#(mode)","cwd":"\#(cwd)","claude_code_version":"2.1.332","#
                + #""mcp_servers":\#(servers)\#(source)}"#)
    }

    static func assistant(_ blocks: String, messageId: String? = "msg_1", uuid: String? = "a-1", parent: String? = nil, error: String? = nil) -> ClaudeInbound {
        let id = messageId.map { #""id":"\#($0)","# } ?? ""
        let own = uuid.map { #","uuid":"\#($0)""# } ?? ""
        let failure = error.map { #","error":"\#($0)""# } ?? ""
        return line(
            #"{"type":"assistant","message":{\#(id)"content":[\#(blocks)]},"parent_tool_use_id":\#(quoted(parent))\#(own)\#(failure)}"#)
    }

    static func toolUse(_ id: String = "toolu_1", name: String = "Bash", input: String = #"{"command":"echo hi"}"#, parent: String? = nil) -> ClaudeInbound {
        assistant(#"{"type":"tool_use","id":"\#(id)","name":"\#(name)","input":\#(input)}"#, parent: parent)
    }

    static func toolResult(_ id: String = "toolu_1", content: String = #""hi""#, isError: Bool = false, structured: String? = nil) -> ClaudeInbound {
        let extra = structured.map { #","tool_use_result":\#($0)"# } ?? ""
        return line(
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"\#(id)","content":\#(content),"is_error":\#(isError)}]}\#(extra)}"#)
    }

    static func userReplay(_ uuid: UUID = ours, content: String = #""do it""#) -> ClaudeInbound {
        line(#"{"type":"user","message":{"content":\#(content)},"uuid":"\#(uuid.uuidString.lowercased())","isReplay":true}"#)
    }

    static func delta(_ text: String, index: Int? = 0, messageId: String? = "msg_1", type: String = "text_delta", parent: String? = nil) -> ClaudeInbound {
        let member = type == "text_delta" ? "text" : "partial_json"
        let at = index.map { #""index":\#($0),"# } ?? ""
        let id = messageId.map { #","api_message_id":"\#($0)""# } ?? ""
        return line(
            #"{"type":"stream_event","event":{"type":"content_block_delta",\#(at)"delta":{"type":"\#(type)","\#(member)":"\#(text)"}},"parent_tool_use_id":\#(quoted(parent))\#(id)}"#)
    }

    static func result(_ subtype: String = "success", isError: Bool = false, text: String? = "done", cost: String = "0.5") -> ClaudeInbound {
        let body = text.map { #","result":"\#($0)""# } ?? ""
        return line(#"{"type":"result","subtype":"\#(subtype)","is_error":\#(isError),"total_cost_usd":\#(cost)\#(body)}"#)
    }

    static func system(_ subtype: String, _ members: String = "") -> ClaudeInbound {
        line(#"{"type":"system","subtype":"\#(subtype)"\#(members.isEmpty ? "" : "," + members)}"#)
    }

    static func lifecycle(_ uuid: UUID = ours, _ state: String) -> ClaudeInbound {
        .commandLifecycle(uuid: uuid, state: state)
    }

    static func quoted(_ value: String?) -> String {
        value.map { #""\#($0)""# } ?? "null"
    }

    static func toolCalls(_ events: [AgentEvent]) -> [ToolCall] {
        items(events).compactMap { item in
            if case .toolCall(let call) = item.kind { call } else { nil }
        }
    }

    static func items(_ events: [AgentEvent]) -> [TimelineItem] {
        events.compactMap { event in
            if case .item(let item) = event { item } else { nil }
        }
    }

    static func call(
        _ id: String = "toolu_1", name: String = "Bash", summary: String = "echo hi", detail: String? = nil,
        status: ToolCall.Status = .running, durationMs: Int? = nil, filePath: String? = nil, added: Int? = nil,
        removed: Int? = nil, question: QuestionPrompt? = nil, parent: String? = nil, userModified: Bool? = nil,
        whole: Bool?? = nil
    ) -> AgentEvent {
        // A `Bash` call says whether its summary is the whole command; by default it is.
        .item(TimelineItem(id: id, at: t0, kind: .toolCall(ToolCall(
            toolUseId: id, name: name, summary: summary, detail: detail, status: status, durationMs: durationMs,
            filePath: filePath, linesAdded: added, linesRemoved: removed, question: question, parentToolUseId: parent,
            userModified: userModified, summaryIsWhole: whole ?? (name == "Bash" ? true : nil)))))
    }

    static func plan(_ steps: [PlanStep], at: Date = t0) -> AgentEvent {
        .item(TimelineItem(id: "plan", at: at, kind: .plan(steps)))
    }

    static func ended(_ outcome: TurnEnd.Outcome, byAgent: Bool = false) -> AgentEvent {
        .turnEnded(TurnEnd(outcome: outcome, startedByAgent: byAgent))
    }

    static func metrics(_ cost: Double? = 0.5, model: String? = "claude-haiku-5-5", context: Double? = nil) -> AgentEvent {
        .metrics(SessionMetrics(model: model, contextUsedPercent: context, costUSD: cost))
    }
}

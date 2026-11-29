import Foundation
import MCProtocol

/// Reads Claude Code's session transcript (`~/.claude/projects/<escaped cwd>/<id>.jsonl`)
/// into timeline items. Pure: it is handed lines and keeps only what matches a tool result
/// to its call, and the task list.
///
/// - Kept: `user` and `assistant` records of the main chain (`isSidechain` false) that
///   have a uuid and a timestamp. Every other record type is dropped by peeking at its
///   `type` before decoding, and so is any line longer than `maxLineBytes`.
/// - Assistant `text` becomes `.assistantText` (id = record uuid, or `uuid:index` when a
///   record holds several blocks); `tool_use` becomes a running `.toolCall` keyed by its
///   `toolu_…` id, and the matching `tool_result` replaces it as succeeded or failed.
///   Thinking is skipped.
/// - TodoWrite, TaskCreate and TaskUpdate become one `.plan` item with id `plan`, replaced
///   on every change.
/// - The person's prompts become `.userMessage`; the interrupt marker becomes the
///   assistant line "Interrupted by you"; meta, injected and command records are hidden.
/// - A call still waiting for its result when the turn ends (`system/turn_duration`) or
///   when it is pushed out of the pending map is reported failed, "did not finish": it
///   never stays running forever (review R2 M-6).
/// - Every string is sanitized here and bounded (replies 64 KiB, prompts 16 KiB, tool
///   detail 4 KiB, summaries 200 characters).
public struct ClaudeTranscriptParser: TimelineParser {
    static let maxAssistantTextBytes = 64 << 10
    static let maxUserTextBytes = 16 << 10
    /// Calls still waiting for a result; the oldest is forgotten past this.
    static let maxPendingCalls = 1024
    static let planItemId = "plan"
    static let interruptText = "Interrupted by you"
    static let unfinishedDetail = "Did not finish"
    /// The system record written when a turn ends.
    static let turnEndSubtype = "turn_duration"

    private struct Header {
        let uuid: String
        let at: Date
    }

    private struct PendingCall: Sendable {
        let startedAt: Date
        let rawName: String
        let name: String
        let summary: String
        let filePath: String?
        let kind: ClaudeToolKind
        /// An `AskUserQuestion` call's question.
        let question: QuestionPrompt?
        /// For a `Bash` call: whether `summary` is its whole command.
        let summaryIsWhole: Bool?
    }

    private let maxLineBytes: Int
    private var pending: [String: PendingCall] = [:]
    private var pendingOrder: [String] = []
    private var plan = ClaudePlan()

    public init(maxLineBytes: Int = 4 << 20) {
        self.maxLineBytes = maxLineBytes
    }

    public mutating func consume(line: Substring) -> [TimelineItem] {
        guard line.utf8.count <= maxLineBytes, let typeRange = ClaudeRecordPeek.typeRange(in: line) else { return [] }
        let type = line[typeRange]
        if type == "system" { return turnEnded(line) }
        if type == "attachment" { return queuedPrompt(line) }
        guard type == "assistant" || type == "user",
              let record = ClaudeJSON.object(from: line),
              !ClaudeJSON.isTrue(record["isSidechain"]),
              let uuid = ClaudeJSON.identifier(record["uuid"]),
              let at = ClaudeJSON.timestamp(record["timestamp"]),
              let message = record["message"] as? ClaudeJSON.Object
        else { return [] }
        let header = Header(uuid: uuid, at: at)
        if type == "assistant" {
            return assistantItems(message["content"], header: header)
        }
        return userItems(record, content: message["content"], header: header)
    }

    // MARK: - Assistant records

    private mutating func assistantItems(_ content: Any?, header: Header) -> [TimelineItem] {
        let blocks = ClaudeJSON.blocks(content)
        var items: [TimelineItem] = []
        for (index, value) in blocks.enumerated() {
            guard let block = value as? ClaudeJSON.Object else { continue }
            let id = blocks.count == 1 ? header.uuid : "\(header.uuid):\(index)"
            switch block["type"] as? String {
            case "text":
                guard let raw = block["text"] as? String else { continue }
                let text = TextSanitizer.multiline(raw, maxBytes: Self.maxAssistantTextBytes)
                if !text.isEmpty {
                    items.append(TimelineItem(id: id, at: header.at, kind: .assistantText(text: text)))
                }
            case "tool_use":
                items += toolUse(block, at: header.at)
            default:
                continue
            }
        }
        return items
    }

    /// The call's item, after the one it pushed out of the pending map (if any).
    private mutating func toolUse(_ block: ClaudeJSON.Object, at: Date) -> [TimelineItem] {
        guard let id = ClaudeJSON.identifier(block["id"]), let rawName = block["name"] as? String else { return [] }
        let input = block["input"] as? ClaudeJSON.Object ?? [:]
        let summary = ClaudeToolSummary.summary(toolName: rawName, input: input)
        let call = PendingCall(
            startedAt: at,
            rawName: rawName,
            name: ClaudeToolSummary.displayName(rawName),
            summary: summary,
            filePath: ClaudeToolSummary.filePath(toolName: rawName, input: input),
            kind: ClaudeToolKind.of(toolName: rawName, input: input),
            question: ClaudeQuestion.prompt(toolName: rawName, input: input),
            summaryIsWhole: ClaudeToolSummary.summaryIsWhole(toolName: rawName, input: input, summary: summary)
        )
        let evicted = remember(call, id: id).flatMap(unfinished).map { [$0] } ?? []
        switch call.kind {
        case .call:
            return evicted + [callItem(id: id, call: call, status: .running)]
        case .todo(let steps):
            return evicted + [TimelineItem(id: Self.planItemId, at: at, kind: .plan(steps))]
        case .taskCreate, .taskUpdate, .silent:
            return evicted
        }
    }

    // MARK: - System records

    /// The end of a main-chain turn: every call still waiting is reported failed.
    private mutating func turnEnded(_ line: Substring) -> [TimelineItem] {
        guard let record = ClaudeJSON.object(from: line),
              record["subtype"] as? String == Self.turnEndSubtype,
              !ClaudeJSON.isTrue(record["isSidechain"])
        else { return [] }
        let items = pendingOrder.compactMap { id in pending[id].flatMap { unfinished((id, $0)) } }
        pending = [:]
        pendingOrder = []
        return items
    }

    /// A call that will get no result, as a failed item; nil for calls without one.
    private func unfinished(_ entry: (id: String, call: PendingCall)) -> TimelineItem? {
        guard case .call = entry.call.kind else { return nil }
        return callItem(id: entry.id, call: entry.call, status: .failed, detail: Self.unfinishedDetail)
    }

    // MARK: - User records

    /// A message the person typed while Claude worked: Claude Code absorbs it mid-turn and
    /// records it as a `queued_command` attachment, never as a `user` record. Only cheap-
    /// to-spot lines are decoded (attachments are often large and of other kinds).
    private func queuedPrompt(_ line: Substring) -> [TimelineItem] {
        guard line.contains(Self.queuedCommandMarker),
              let record = ClaudeJSON.object(from: line),
              !ClaudeJSON.isTrue(record["isSidechain"]),
              let attachment = record["attachment"] as? ClaudeJSON.Object,
              attachment["type"] as? String == "queued_command",
              (attachment["commandMode"] as? String ?? "prompt") == "prompt",
              ClaudeUserPrompt.isFromPerson(attachment),
              let uuid = ClaudeJSON.identifier(record["uuid"]),
              let at = ClaudeJSON.timestamp(record["timestamp"]),
              let raw = attachment["prompt"] as? String ?? ClaudeUserPrompt.text(of: attachment["prompt"]),
              !ClaudeUserPrompt.isInjected(raw)
        else { return [] }
        let text = TextSanitizer.multiline(raw, maxBytes: Self.maxUserTextBytes)
        return text.isEmpty ? [] : [TimelineItem(id: uuid, at: at, kind: .userMessage(text: text))]
    }

    static let queuedCommandMarker = "\"queued_command\""

    private mutating func userItems(_ record: ClaudeJSON.Object, content: Any?, header: Header) -> [TimelineItem] {
        let results = ClaudeJSON.blocks(content)
            .compactMap { $0 as? ClaudeJSON.Object }
            .filter { $0["type"] as? String == "tool_result" }
        if !results.isEmpty {
            return results.compactMap { toolResult($0, toolUseResult: record["toolUseResult"], at: header.at) }
        }
        guard ClaudeUserPrompt.isFromPerson(record), let raw = ClaudeUserPrompt.text(of: content) else { return [] }
        if ClaudeUserPrompt.isInterrupt(raw) {
            return [TimelineItem(id: header.uuid, at: header.at, kind: .assistantText(text: Self.interruptText))]
        }
        guard !ClaudeUserPrompt.isInjected(raw) else { return [] }
        let text = TextSanitizer.multiline(raw, maxBytes: Self.maxUserTextBytes)
        guard !text.isEmpty else { return [] }
        return [TimelineItem(id: header.uuid, at: header.at, kind: .userMessage(text: text))]
    }

    private mutating func toolResult(_ block: ClaudeJSON.Object, toolUseResult: Any?, at: Date) -> TimelineItem? {
        guard let id = ClaudeJSON.identifier(block["tool_use_id"]), let call = forget(id: id) else { return nil }
        let failed = ClaudeJSON.isTrue(block["is_error"])
        switch call.kind {
        case .call:
            let lines = failed ? nil : ClaudeToolResult.lineCounts(toolName: call.rawName, toolUseResult: toolUseResult)
            let durationMs = max(0, Int((at.timeIntervalSince(call.startedAt) * 1000).rounded()))
            // A skipped question fails; its answers come with a result that did not.
            let question = failed ? call.question : call.question.map {
                ClaudeQuestion.answered($0, toolUseResult: toolUseResult)
            }
            return callItem(
                id: id, call: call, status: failed ? .failed : .succeeded,
                detail: ClaudeToolResult.detail(block["content"]), durationMs: durationMs, lines: lines,
                question: question
            )
        case .taskCreate(let task) where !failed:
            plan.create(task, toolUseResult: toolUseResult)
            return TimelineItem(id: Self.planItemId, at: at, kind: .plan(plan.steps))
        case .taskUpdate(let update) where !failed:
            plan.update(update)
            return TimelineItem(id: Self.planItemId, at: at, kind: .plan(plan.steps))
        case .taskCreate, .taskUpdate, .todo, .silent:
            return nil
        }
    }

    // MARK: - Calls

    private func callItem(
        id: String,
        call: PendingCall,
        status: ToolCall.Status,
        detail: String? = nil,
        durationMs: Int? = nil,
        lines: (added: Int, removed: Int)? = nil,
        question: QuestionPrompt? = nil
    ) -> TimelineItem {
        let toolCall = ToolCall(
            toolUseId: id, name: call.name, summary: call.summary, detail: detail, status: status,
            durationMs: durationMs, filePath: call.filePath,
            linesAdded: lines?.added, linesRemoved: lines?.removed, question: question ?? call.question,
            summaryIsWhole: call.summaryIsWhole
        )
        return TimelineItem(id: id, at: call.startedAt, kind: .toolCall(toolCall))
    }

    /// Returns the oldest call when it had to be forgotten to stay within the bound.
    private mutating func remember(_ call: PendingCall, id: String) -> (id: String, call: PendingCall)? {
        if pending.updateValue(call, forKey: id) == nil {
            pendingOrder.append(id)
        }
        guard pendingOrder.count > Self.maxPendingCalls else { return nil }
        let oldest = pendingOrder.removeFirst()
        return pending.removeValue(forKey: oldest).map { (oldest, $0) }
    }

    private mutating func forget(id: String) -> PendingCall? {
        guard let call = pending.removeValue(forKey: id) else { return nil }
        pendingOrder.removeAll { $0 == id }
        return call
    }
}

import Foundation
import MCProtocol

/// A tool call waiting for its result.
struct PendingCall: Sendable {
    let startedAt: Date
    let rawName: String
    let name: String
    let summary: String
    let filePath: String?
    let kind: ClaudeToolKind
    /// An `AskUserQuestion` call's question.
    let question: QuestionPrompt?
    /// The Task call a subagent made this one under.
    let parentToolUseId: String?
    /// For a `Bash` call: whether `summary` is its whole command.
    let summaryIsWhole: Bool?
    /// A subagent's call: the tokens its subagent used, as last reported.
    var tokens: Int?

    func item(
        id: String, status: ToolCall.Status, detail: String? = nil, durationMs: Int? = nil,
        lines: (added: Int, removed: Int)? = nil, question answered: QuestionPrompt? = nil, userModified: Bool? = nil
    ) -> AgentEvent {
        .item(TimelineItem(id: id, at: startedAt, kind: .toolCall(ToolCall(
            toolUseId: id, name: name, summary: summary, detail: detail, status: status, durationMs: durationMs,
            filePath: filePath, linesAdded: lines?.added, linesRemoved: lines?.removed, question: answered ?? question,
            parentToolUseId: parentToolUseId, userModified: userModified, summaryIsWhole: summaryIsWhole, tokens: tokens))))
    }
}

/// How many text blocks of one message were seen, streamed and final. Both are counted in
/// order, so the n-th streamed text block and the n-th final one share an item id whatever
/// other blocks (thinking, tool calls) sit between them.
struct TextBlocks: Sendable {
    /// The stream's block index → that block's place among the message's text blocks.
    var streamed: [Int: Int] = [:]
    var finals = 0
}

extension ClaudeEventMapper {
    // MARK: Assistant lines

    /// An `assistant` line: its text and tool calls, and the error the turn will fail with.
    mutating func assistant(_ message: ClaudeMessage, at now: Date) -> [AgentEvent] {
        var events: [AgentEvent] = []
        if let error = message.error {
            let kind = Self.failureKind(error)
            turnFailure = kind
            if kind == .auth { events.append(.notice(.authRequired)) }
        }
        turnHasOutput = true
        for block in message.content {
            switch block {
            case .text(let raw): events += text(raw, in: message, at: now)
            case .toolUse(let id, let name, let input): events += toolUse(id: id, name: name, input: input, in: message, at: now)
            default: continue
            }
        }
        return events
    }

    private static func failureKind(_ error: String) -> TurnEnd.FailureKind {
        switch error {
        case "authentication_failed", "oauth_org_not_allowed": .auth
        case "rate_limit": .usageLimit
        default: .other
        }
    }

    /// A final text block. A subagent's words are not the conversation's: only its tool
    /// calls are shown, under their parent.
    private mutating func text(_ raw: String, in message: ClaudeMessage, at now: Date) -> [AgentEvent] {
        guard message.parentToolUseId == nil, !raw.isEmpty, let key = message.messageId ?? message.uuid else { return [] }
        var blocks = texts.remove(key) ?? TextBlocks()
        let id = Self.textItemId(key, blocks.finals)
        blocks.finals += 1
        texts.set(key, blocks)
        let text = TextSanitizer.multiline(raw, maxBytes: Self.maxAssistantTextBytes)
        return text.isEmpty ? [] : [.item(TimelineItem(id: id, at: now, kind: .assistantText(text: text)))]
    }

    /// A streamed piece of assistant text. Only `text_delta` is text: a tool's input (a plan
    /// among them) streams as `input_json_delta` and is never shown as the assistant's words.
    /// The piece is bounded and otherwise passed on as sent (see the type's note). A delta
    /// that names no message belongs to the main thread's message that is streaming now: the
    /// one its last `message_start` named, until its `message_stop`. With none, it is dropped.
    mutating func streamed(_ event: ClaudeStreamEvent) -> [AgentEvent] {
        guard event.parentToolUseId == nil else { return [] }
        if event.type == "message_start" { streamingMessage = event.messageId }
        if event.type == "message_stop" { streamingMessage = nil }
        guard event.type == "content_block_delta", case .text(let raw)? = event.delta, !raw.isEmpty,
              let key = event.messageId ?? streamingMessage, let index = event.index
        else { return [] }
        turnHasOutput = true
        var blocks = texts.remove(key) ?? TextBlocks()
        let place = blocks.streamed[index] ?? blocks.streamed.count
        let fits = place < Self.maxTextBlocks
        if fits { blocks.streamed[index] = place }
        texts.set(key, blocks)
        return fits ? [.textDelta(itemId: Self.textItemId(key, place), text: String(raw.prefix(Self.maxDeltaCharacters)))] : []
    }

    private static func textItemId(_ message: String, _ place: Int) -> String {
        "\(message):t\(place)"
    }

    // MARK: Tool calls

    /// True when `id` cannot be the id of another kind of item: not a UUID (our messages),
    /// without `:` (text and notices), and not the plan's.
    private static func isToolItemId(_ id: String) -> Bool {
        !id.contains(":") && UUID(uuidString: id) == nil && id != planItemId
    }

    private mutating func toolUse(id: String, name: String, input: JSONValue, in message: ClaudeMessage, at now: Date) -> [AgentEvent] {
        // The parent is a tool call too: an id of another kind is not passed on.
        guard Self.isToolItemId(id), message.parentToolUseId.map(Self.isToolItemId) ?? true else { return [] }
        let fields = input.foundationValue as? ClaudeJSON.Object ?? [:]
        let kind = ClaudeToolKind.of(toolName: name, input: fields)
        // A subagent's task list is its own, not the session's plan.
        guard kind.isCall || message.parentToolUseId == nil else { return [] }
        let summary = ClaudeToolSummary.summary(toolName: name, input: fields)
        let call = PendingCall(
            startedAt: now, rawName: name, name: ClaudeToolSummary.displayName(name), summary: summary,
            filePath: ClaudeToolSummary.filePath(toolName: name, input: fields), kind: kind,
            question: name == QuestionLimits.toolName ? QuestionPrompt.parse(toolInput: input) : nil,
            parentToolUseId: message.parentToolUseId,
            summaryIsWhole: ClaudeToolSummary.summaryIsWhole(toolName: name, input: fields, summary: summary), tokens: nil)
        calls.set(id, call)
        switch kind {
        case .call: return [call.item(id: id, status: .running)]
        case .todo(let steps): return [planItem(steps, at: now)]
        case .taskCreate, .taskUpdate, .silent: return []
        }
    }

    /// The results in a `user` line; `nil` when it holds none. The line's `tool_use_result`
    /// describes its result only when there is just one.
    mutating func toolResults(_ message: ClaudeMessage, at now: Date) -> [AgentEvent]? {
        let results = message.content.compactMap { block -> (id: String, content: JSONValue, failed: Bool)? in
            if case .toolResult(let id, let content, let failed) = block { (id, content, failed) } else { nil }
        }
        guard !results.isEmpty else { return nil }
        turnHasOutput = true
        let fields = results.count == 1 ? message.toolUseResult?.foundationValue : nil
        return results.flatMap { finish($0.id, content: $0.content, failed: $0.failed, fields: fields, at: now) }
    }

    private mutating func finish(_ id: String, content: JSONValue, failed: Bool, fields: Any?, at now: Date) -> [AgentEvent] {
        guard var call = calls.remove(id) else { return [] }
        switch call.kind {
        case .call:
            call.tokens = Self.resultTokens(of: call, fields: fields) ?? call.tokens
            // A skipped question fails; its answers come with a result that did not.
            let question = failed ? nil : call.question.map { ClaudeQuestion.answered($0, toolUseResult: fields) }
            return [call.item(
                id: id, status: failed ? .failed : .succeeded, detail: ClaudeToolResult.detail(content.foundationValue),
                durationMs: max(0, Int((now.timeIntervalSince(call.startedAt) * 1_000).rounded())),
                lines: failed ? nil : ClaudeToolResult.lineCounts(toolName: call.rawName, toolUseResult: fields),
                question: question, userModified: (fields as? ClaudeJSON.Object)?["userModified"] as? Bool)]
        case .taskCreate(let task) where !failed:
            plan.create(task, toolUseResult: fields)
            return [planItem(plan.steps, at: now)]
        case .taskUpdate(let update) where !failed:
            plan.update(update)
            return [planItem(plan.steps, at: now)]
        case .taskCreate, .taskUpdate, .todo, .silent:
            return []
        }
    }

    private func planItem(_ steps: [PlanStep], at now: Date) -> AgentEvent {
        .item(TimelineItem(id: Self.planItemId, at: now, kind: .plan(steps)))
    }
}

private extension ClaudeToolKind {
    var isCall: Bool {
        if case .call = self { true } else { false }
    }
}

private extension JSONValue {
    /// The value as `JSONSerialization` reads JSON, which is what the transcript's readers
    /// (`ClaudeToolSummary`, `ClaudeToolResult`, `ClaudePlan`, `ClaudeQuestion`) take.
    var foundationValue: Any {
        switch self {
        case .null: NSNull()
        case .bool(let value): value
        case .number(let value): NSNumber(value: value)
        case .string(let value): value
        case .array(let items): items.map(\.foundationValue)
        case .object(let members): members.mapValues(\.foundationValue)
        }
    }
}

/// An insertion-ordered map that forgets its oldest entry past `limit` (`BoundedMap`, as a
/// `Sendable` value the mapper can hold).
struct RecentMap<Value: Sendable>: Sendable {
    let limit: Int
    private var keys: [String] = []
    private var values: [String: Value] = [:]

    init(limit: Int) {
        self.limit = limit
    }

    mutating func set(_ key: String, _ value: Value) {
        if values.updateValue(value, forKey: key) == nil {
            keys.append(key)
        }
        if keys.count > limit {
            values[keys.removeFirst()] = nil
        }
    }

    var count: Int { keys.count }

    func value(_ key: String) -> Value? {
        values[key]
    }

    /// Forgets every entry `isKept` refuses.
    mutating func keep(_ isKept: (Value) -> Bool) {
        values = values.filter { isKept($0.value) }
        keys.removeAll { values[$0] == nil }
    }

    mutating func remove(_ key: String) -> Value? {
        guard let value = values.removeValue(forKey: key) else { return nil }
        keys.removeAll { $0 == key }
        return value
    }
}

import Foundation
import MCProtocol

/// `ThreadItem`s as timeline rows: the same mapping for the live stream (`item/started`,
/// `item/completed`) and for `thread/turns/list`.
extension CodexEventMapper {
    /// What kind of row an id shows. An id keeps the first one it was used for.
    enum ItemTag: Sendable {
        case user, assistant, tool, plan, notice
    }

    struct ItemMark: Sendable {
        let tag: ItemTag
        /// The hash of the row last shown for the id; `nil` when none was.
        var digest: Int?
        /// The item completed: its stream is over, and a late delta is dropped.
        var closed = false
    }

    /// A tool call that started and has not completed.
    struct RunningCall: Sendable {
        let at: Date
        var call: ToolCall
        /// The end of a command's streamed output, as sent.
        var output = ""
        var shownAt: Date?
    }

    /// A file change of the running turn: its row, and what its approval shows.
    struct Patch: Sendable {
        let at: Date
        var call: ToolCall
        let paths: [String]
        /// The changes in full, or `nil` when they cannot all be shown: its approval is then
        /// deny-only.
        let input: JSONValue?
    }

    /// Rows the host adds itself (`LiveTimeline`'s notices) start with this: no item may.
    static let hostIdPrefix = "octopod-"
    private static let idPunctuation: Set = [UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "-")]
    static let shellTool = "Shell"
    static let editTool = "Patch"
    static let searchTool = "WebSearch"
    static let imageTool = "ViewImage"
    /// A `spawnAgent` call: it starts a subagent.
    static let agentTool = "Agent"
    /// Every other collab call (`wait`, `sendInput`, `closeAgent`…): it acts on subagents.
    static let collabTool = "Agents"
    static let spawnTool = "spawnAgent"
    static let mcpPrefix = "mcp__"
    static let unnamedCommand = "command"
    static let unnamedPatch = "patch"
    static let unnamedSearch = "web search"
    static let unnamedImage = "image"
    static let attachmentText = "[attachment]"
    static let compactedText = "Conversation compacted"
    static let reviewText = "Review started"
    static let subAgentVerbs = ["started": "started", "interrupted": "was interrupted", "completed": "finished"]
    static let maxPatchFiles = 64
    static let maxHistoryTurns = 512
    /// A week: a longer duration is garbage, not a call.
    static let maxDurationMs = 7 * 24 * 3_600 * 1_000
    /// A turn of a history page may claim to have started this far ahead of the host's clock.
    static let maxClockSkew: TimeInterval = 24 * 3_600

    // MARK: Entry points

    mutating func itemReported(_ params: JSONValue, final: Bool, at now: Date) -> [AgentEvent] {
        guard let raw = params["item"], let item = CodexThreadItem.decode(raw) else { return [] }
        return events(for: item, raw: raw, final: final, at: now)
    }

    /// The rows of `thread/turns/list` pages, oldest first, through the live mapping: the same
    /// ids, so a row read from history and the same row streamed later are one row. A history
    /// item is never running: one that did not complete is shown as failed.
    mutating func history(_ turns: [JSONValue], at now: Date) -> [TimelineItem] {
        readingHistory = true
        defer { readingHistory = false }
        var items: [TimelineItem] = []
        for turn in turns.prefix(Self.maxHistoryTurns) {
            let at = Self.startTime(of: turn, now: now)
            for raw in WireField.array(turn, "items") ?? [] {
                guard let item = CodexThreadItem.decode(raw) else { continue }
                for case .item(let row) in events(for: item, raw: raw, final: true, at: at) {
                    items.append(row)
                }
            }
        }
        return items
    }

    /// Every running tool call as failed, oldest first; none is left running.
    mutating func closeRunning() -> [AgentEvent] {
        let open = running.entries
        running.removeAll()
        var events: [AgentEvent] = []
        for entry in open {
            events.append(close(entry.key, entry.value))
        }
        return events
    }

    // MARK: Items

    private mutating func events(for item: CodexThreadItem, raw: JSONValue, final: Bool, at now: Date) -> [AgentEvent] {
        switch item {
        case .userMessage(let message): return userMessage(message, at: now)
        case .agentMessage(let message):
            return show(message.id, .assistant, Self.text(message.text, maxBytes: CodexShown.assistantBytes).map(TimelineItem.Kind.assistantText), final: final, at: now)
        case .commandExecution(let command):
            return tool(Self.call(command, final: final, streamed: running.value(command.id)?.output), at: now)
        case .fileChange(let change): return patch(change, raw: raw, final: final, at: now)
        case .mcpToolCall(let call): return tool(Self.call(call, final: final), at: now)
        case .webSearch(let search): return tool(Self.call(search, final: final), at: now)
        case .collabAgentToolCall(let call): return collab(call, final: final, at: now)
        case .imageView(let id, let path): return tool(Self.imageCall(id: id, path: path), at: now)
        case .plan(let id, let text): return show(id, .plan, Self.planKind(text), final: final, at: now)
        case .subAgentActivity(let activity): return show(activity.id, .notice, Self.notice(activity), final: final, at: now)
        case .contextCompaction(let id): return compaction(id, final: final, at: now)
        case .reviewMode(let id, let entered, let text): return review(id, entered: entered, text: text, final: final, at: now)
        case .unknown: return []
        }
    }

    /// A message of ours keeps the id the client gave it (`clientUserMessageId`), so the
    /// client's own bubble is replaced in place, and is reported as delivered once.
    private mutating func userMessage(_ message: CodexUserMessage, at now: Date) -> [AgentEvent] {
        let ours = message.clientId.flatMap(UUID.init(uuidString:))
        let id = ours?.uuidString.lowercased() ?? message.id
        let texts = message.content.compactMap { part -> String? in
            if case .text(let text) = part { text } else { nil }
        }
        let raw = texts.isEmpty && !message.content.isEmpty ? Self.attachmentText : texts.joined(separator: "\n")
        var events = show(id, .user, Self.text(raw, maxBytes: CodexShown.userBytes).map(TimelineItem.Kind.userMessage), final: true, at: now)
        if let ours, !readingHistory, accepts(id, as: .user), delivered.value(id) == nil {
            delivered.set(id, true)
            events.append(.inputState(clientId: ours, .delivered))
        }
        return events
    }

    private mutating func compaction(_ id: String, final: Bool, at now: Date) -> [AgentEvent] {
        guard final else {
            return accepts(id, as: .notice) ? show(id, .notice, nil, final: false, at: now) + [.notice(.compacting)] : []
        }
        let row = show(id, .notice, .notice(text: Self.compactedText), final: true, at: now)
        return readingHistory || row.isEmpty ? row : compacted() + row
    }

    /// Entering review mode is a notice; leaving it carries the review itself, which is the
    /// agent's reply.
    private mutating func review(_ id: String, entered: Bool, text: String, final: Bool, at now: Date) -> [AgentEvent] {
        guard entered else {
            return show(id, .assistant, Self.text(text, maxBytes: CodexShown.assistantBytes).map(TimelineItem.Kind.assistantText), final: final, at: now)
        }
        let about = CodexShown.line(text)
        return show(id, .notice, .notice(text: about.isEmpty ? Self.reviewText : "\(Self.reviewText): \(about)"), final: final, at: now)
    }

    private mutating func patch(_ change: CodexFileChangeItem, raw: JSONValue, final: Bool, at now: Date) -> [AgentEvent] {
        let call = Self.call(change, final: final)
        let events = tool(call, at: now)
        guard !readingHistory, accepts(change.id, as: .tool) else { return events }
        // A change Codex sent that could not be read is missing from `change`, and one without
        // a `diff` reads as an empty one: either way the patch is not whole.
        let isWhole = WireField.array(raw, "changes").map { sent in
            sent.count == change.changes.count && sent.allSatisfy { WireField.string($0, "diff") != nil }
        } == true
        let known = patches.value(change.id)
        let input = isWhole ? Self.patchInput(change) : nil
        let forgotten = patches.set(change.id, Patch(
            at: known?.at ?? now, call: call, paths: change.changes.prefix(Self.maxPatchFiles).map(\.path), input: input))
        // An approval shows the patch as it was when it was asked. A patch that differs now,
        // or one this table no longer remembers (so nobody can say it is the same), is not
        // what was shown: its approval goes. So does the approval of a patch forgotten to
        // make room, which could otherwise change unseen.
        var withdrawn = known.map { $0.input == input } ?? false ? [] : patchChanged(change.id)
        if let forgotten { withdrawn += patchChanged(forgotten.key) }
        return events + withdrawn
    }

    // MARK: Showing rows

    /// True when `id` may show a row of kind `tag`: it is an id Octopod accepts, and it was
    /// not used for another kind of row.
    func accepts(_ id: String, as tag: ItemTag) -> Bool {
        Self.isItemId(id) && seen.value(id).map { $0.tag == tag } ?? true
    }

    /// The row for `id`, when it may be shown and differs from what `id` shows now. Without
    /// a `kind` the id is only remembered as `tag`'s.
    mutating func show(_ id: String, _ tag: ItemTag, _ kind: TimelineItem.Kind?, final: Bool, at: Date) -> [AgentEvent] {
        guard accepts(id, as: tag) else { return [] }
        var mark = seen.value(id) ?? ItemMark(tag: tag)
        let digest = kind?.hashValue ?? mark.digest
        let changed = digest != mark.digest
        mark.digest = digest
        mark.closed = mark.closed || final
        seen.set(id, mark)
        guard let kind, changed || readingHistory else { return [] }
        return [.item(TimelineItem(id: id, at: at, kind: kind))]
    }

    /// A tool call's row. A running one is remembered until it completes, so it can be
    /// closed when its turn or the process ends; it keeps the time it started at.
    mutating func tool(_ call: ToolCall, at now: Date) -> [AgentEvent] {
        let id = call.toolUseId
        guard accepts(id, as: .tool) else { return [] }
        let known = running.value(id)
        let at = known?.at ?? now
        var events: [AgentEvent] = []
        if call.status == .running {
            var entry = known ?? RunningCall(at: at, call: call)
            entry.call = call
            if let evicted = running.set(id, entry) { events.append(close(evicted.key, evicted.value)) }
        } else {
            running.remove(id)
        }
        return events + show(id, .tool, .toolCall(call), final: call.status != .running, at: at)
    }

    /// The call as failed, with the output it had streamed.
    private mutating func close(_ id: String, _ entry: RunningCall) -> AgentEvent {
        let detail = entry.output.isEmpty ? entry.call.detail : Self.outputDetail(entry.output)
        let call = Self.rebuilt(entry.call, status: .failed, detail: detail)
        spawnClosed(id, as: call)
        _ = show(id, .tool, .toolCall(call), final: true, at: entry.at)
        return .item(TimelineItem(id: id, at: entry.at, kind: .toolCall(call)))
    }

    // MARK: Reading

    /// 1 to 128 ASCII letters, digits, `.`, `_` and `-`, and not the host's own `octopod-` ids.
    static func isItemId(_ id: String) -> Bool {
        (1...WireField.maxIdBytes).contains(id.utf8.count) && !id.hasPrefix(hostIdPrefix)
            && id.utf8.allSatisfy { byte in
                (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                    || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) || idPunctuation.contains(byte)
            }
    }

    /// Cleaned multi-line text, or `nil` when nothing visible is left.
    static func text(_ raw: String, maxBytes: Int) -> String? {
        CodexShown.nonBlank(CodexShown.block(raw, maxBytes: maxBytes))
    }

    static func outputDetail(_ output: String) -> String? {
        CodexShown.nonBlank(CodexShown.tail(output, maxBytes: CodexShown.detailBytes))
    }

    static func rebuilt(
        _ call: ToolCall, status: ToolCall.Status? = nil, detail: String?, added: Int? = nil, removed: Int? = nil
    ) -> ToolCall {
        ToolCall(
            toolUseId: call.toolUseId, name: call.name, summary: call.summary, detail: detail, status: status ?? call.status,
            durationMs: call.durationMs, filePath: call.filePath, linesAdded: added ?? call.linesAdded,
            linesRemoved: removed ?? call.linesRemoved, summaryIsWhole: call.summaryIsWhole, tokens: call.tokens)
    }

    /// When the turn started (seconds since 1970), or `now` when it does not say or names a
    /// time no turn can have.
    private static func startTime(of turn: JSONValue, now: Date) -> Date {
        guard let seconds = WireField.int(turn, "startedAt"), seconds > 0,
              Double(seconds) <= now.timeIntervalSince1970 + maxClockSkew
        else { return now }
        return Date(timeIntervalSince1970: Double(seconds))
    }

    private static func notice(_ activity: CodexSubAgentActivity) -> TimelineItem.Kind? {
        guard let verb = subAgentVerbs[activity.kind] else { return nil }
        let name = CodexShown.line(activity.agentPath, maxLength: CodexShown.nameLength)
        return .notice(text: name.isEmpty ? "A subagent \(verb)" : "Subagent \(name) \(verb)")
    }
}

// MARK: - Tool calls

extension CodexEventMapper {
    /// A call that is not final is running unless it already says how it ended. A final one
    /// that does not say it completed failed: declined, interrupted, or a status this
    /// version does not know.
    private static func status(_ status: CodexItemStatus, final: Bool) -> ToolCall.Status {
        switch status {
        case .completed: .succeeded
        case .inProgress, .unknown: final ? .failed : .running
        case .failed, .declined, .interrupted: .failed
        }
    }

    private static func duration(_ milliseconds: Int?) -> Int? {
        milliseconds.flatMap { (0...maxDurationMs).contains($0) ? $0 : nil }
    }

    /// A command: its summary is the command inside Codex's shell wrapper, its detail the end
    /// of its output. A command that exited with a status other than zero failed.
    private static func call(_ item: CodexCommandExecution, final: Bool, streamed: String?) -> ToolCall {
        let command = CodexShown.command(item.command)
        let summary = CodexShown.line(command)
        var status = status(item.status, final: final)
        if status == .succeeded, let code = item.exitCode, code != 0 { status = .failed }
        return ToolCall(
            toolUseId: item.id, name: shellTool, summary: summary.isEmpty ? unnamedCommand : summary,
            detail: (item.aggregatedOutput ?? streamed).flatMap(outputDetail), status: status, durationMs: duration(item.durationMs),
            summaryIsWhole: CommandSummary.isWhole(command, summary: summary))
    }

    /// A patch as one row, so the approval that names the item points at it: the file when
    /// there is one, else how many; the lines added and removed over all of them.
    private static func call(_ item: CodexFileChangeItem, final: Bool) -> ToolCall {
        let changes = item.changes.prefix(maxPatchFiles)
        let counted = changes.compactMap(stats)
        let targets = changes.map { change -> String in
            if case .update(let moved?) = change.kind { "\(change.path) → \(moved)" } else { change.path }
        }
        let summary = CodexShown.line(targets.count == 1 ? targets[0] : "\(item.changes.count) files: " + targets.joined(separator: ", "))
        let diffs = zip(targets, changes).map { target, change in
            let diff = CodexShown.head(change.diff, maxBytes: 2 * CodexShown.detailBytes)
            return changes.count == 1 ? diff : target + "\n" + diff
        }
        let path = changes.count == 1 ? CodexShown.line(changes[0].path, maxLength: CodexShown.pathLength) : ""
        return ToolCall(
            toolUseId: item.id, name: editTool, summary: changes.isEmpty || summary.isEmpty ? unnamedPatch : summary,
            detail: text(diffs.joined(separator: "\n"), maxBytes: CodexShown.detailBytes), status: status(item.status, final: final),
            filePath: path.isEmpty ? nil : path, linesAdded: counted.isEmpty ? nil : counted.reduce(0) { $0 + $1.added },
            linesRemoved: counted.isEmpty ? nil : counted.reduce(0) { $0 + $1.removed })
    }

    /// The lines one change adds and removes: a new or deleted file's `diff` is its content.
    private static func stats(_ change: CodexFileUpdate) -> CodexDiffStats? {
        switch change.kind {
        case .add: CodexDiffStats(added: CodexShown.lineCount(change.diff))
        case .delete: CodexDiffStats(removed: CodexShown.lineCount(change.diff))
        case .update: CodexDiffStats(diff: change.diff)
        case .unknown: nil
        }
    }

    /// What a patch's approval shows: every change with its whole diff. `nil` when the patch
    /// is empty, has a change of a kind this version does not know, or is too long for a
    /// card to show whole.
    static func patchInput(_ item: CodexFileChangeItem) -> JSONValue? {
        let size = item.changes.reduce(0) { $0 + $1.path.utf8.count + $1.diff.utf8.count }
        guard (1...maxPatchFiles).contains(item.changes.count), size <= Headline.maxDetailBytes else { return nil }
        var changes: [JSONValue] = []
        for change in item.changes {
            var members: [String: JSONValue] = ["path": .string(change.path), "diff": .string(change.diff)]
            switch change.kind {
            case .add: members["kind"] = .string("add")
            case .delete: members["kind"] = .string("delete")
            case .update(let moved):
                members["kind"] = .string("update")
                members["movePath"] = moved.map(JSONValue.string)
            case .unknown: return nil
            }
            changes.append(.object(members))
        }
        return .array(changes)
    }

    /// An MCP tool's call, named as Claude Code names one (`mcp__server__tool`).
    private static func call(_ item: CodexMcpToolCall, final: Bool) -> ToolCall {
        let server = CodexShown.line(item.server, maxLength: CodexShown.nameLength)
        let tool = CodexShown.line(item.tool, maxLength: CodexShown.nameLength)
        let arguments = item.arguments == .null ? "" : CodexShown.line(CodexShown.json(item.arguments))
        var result = item.error
        if result == nil, let content = item.result {
            let texts = (WireField.array(content, "content") ?? []).compactMap { WireField.string($0, "text") }
            result = texts.isEmpty ? CodexShown.json(content) : texts.joined(separator: "\n")
        }
        return ToolCall(
            toolUseId: item.id, name: "\(mcpPrefix)\(server.isEmpty ? "mcp" : server)__\(tool.isEmpty ? "tool" : tool)",
            summary: arguments.isEmpty ? (tool.isEmpty ? "tool" : tool) : arguments,
            detail: result.flatMap { text($0, maxBytes: CodexShown.detailBytes) },
            status: item.error == nil ? status(item.status, final: final) : .failed, durationMs: duration(item.durationMs))
    }

    /// A web search has no status: it runs until its item completes.
    private static func call(_ item: CodexWebSearch, final: Bool) -> ToolCall {
        let query = CodexShown.line(item.query)
        return ToolCall(
            toolUseId: item.id, name: searchTool, summary: query.isEmpty ? unnamedSearch : query, status: final ? .succeeded : .running)
    }

    /// A call to one of Codex's subagent tools (`spawnAgent`, `wait`, …).
    static func call(_ item: CodexCollabAgentCall, final: Bool) -> ToolCall {
        let tool = CodexShown.line(item.tool, maxLength: CodexShown.nameLength)
        let prompt = CodexShown.line(item.prompt ?? "")
        let summary = [tool, prompt].filter { !$0.isEmpty }.joined(separator: ": ")
        let name = item.tool == spawnTool ? agentTool : collabTool
        return ToolCall(
            toolUseId: item.id, name: name, summary: summary.isEmpty ? name : summary,
            detail: item.prompt.flatMap { text($0, maxBytes: CodexShown.detailBytes) }, status: status(item.status, final: final))
    }

    private static func imageCall(id: String, path: String) -> ToolCall {
        let shown = CodexShown.line(path, maxLength: CodexShown.pathLength)
        return ToolCall(
            toolUseId: id, name: imageTool, summary: shown.isEmpty ? unnamedImage : CodexShown.line(shown), status: .succeeded,
            filePath: shown.isEmpty ? nil : shown)
    }
}

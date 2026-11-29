import Foundation
import MCProtocol

/// Turns the decoded stream-json lines of one `claude -p` process into `AgentEvent`s
/// (spec §4.2). Pure: one per session, fed in order, with the clock passed in.
///
/// Every line is the agent's, so nothing reaches an event as it came:
/// - Text is sanitized (`TextSanitizer`: escape sequences, bidi and other hidden scalars) and
///   bounded. Two things are passed on as sent, because they must go back to the CLI
///   unchanged: a tool's input (`ApprovalRequest.Kind`) and a streamed delta, which
///   `LiveTimeline` sanitizes once joined (an escape sequence may span two deltas).
/// - Item ids are built from ids C1 already checked, and each kind has its own shape: a
///   UUID for a message of ours, `<message>:t<n>` for assistant text, `plan`,
///   `notice:claude:<uuid or digest>`, and a tool id that is none of those.
/// - Every list and table is bounded; past a bound the oldest entry or the newcomer goes.
///
/// A turn runs from a `system/init` to the next `result`. A running tool is not closed here
/// when a turn or the process ends: `LiveTimeline` does that from `turnEnded` and `exited`.
struct ClaudeEventMapper: Sendable {
    static let maxOpenApprovals = 256
    static let maxQueuedInputs = 256
    static let maxPendingCalls = 1_024
    /// Messages whose text blocks are being counted, and our own messages seen echoed.
    static let maxTrackedMessages = 64
    static let maxTextBlocks = 512
    static let maxServers = 128
    static let maxAssistantTextBytes = 256 << 10
    static let maxUserTextBytes = 16 << 10
    static let maxDeltaCharacters = 64 << 10
    static let maxStderrBytes = 16 << 10
    static let maxPathLength = 1_024
    static let maxNameLength = 128
    static let maxFailureLength = 300
    static let maxSubscriptionLength = 64
    static let maxTaskSummaryLength = 160
    static let maxHookNameLength = 64
    /// Tasks whose start, launching call and tokens are remembered (`ClaudeTaskMeta`).
    static let maxTrackedTasks = 256
    /// A token-only change of the background list goes out at most this often.
    static let tokenReportInterval: TimeInterval = 1.5
    static let planItemId = "plan"
    static let noticeIdPrefix = "notice:claude:"
    static let compactedText = "Conversation compacted"
    static let newConversationText = "New conversation"
    /// `AgentNotice.warning` codes, not text for a reader.
    static let apiKeyWarning = "api-key"
    static let hookWarning = "hook-failed"
    static let subscriptionKeySource = "none"
    static let interruptedSubtype = "error_during_execution"

    /// Octopod's id for the session this mapper belongs to.
    let sessionId: String
    /// The subscription's kind from the `initialize` reply, for `ready`. The session sets it.
    var subscription: String?
    private let ourMessageIds: @Sendable (UUID) -> Bool

    private(set) var turnIsRunning = false
    /// The folder of the last `system/init`, when it is a plain absolute path.
    private(set) var lastCwd: String?
    /// The conversation the last `system/init` named.
    private(set) var conversation: String?
    private var hasEnded = false
    private var isReady = false
    private var startedByAgent = false
    /// A background task ended and no message of ours followed: the next turn is the agent's.
    private var agentWake = false
    var turnHasOutput = false
    var turnFailure: TurnEnd.FailureKind?
    private var model: String?
    private var metrics: SessionMetrics?
    private var limits: AgentLimits?
    private var servers: [McpServerInfo]?
    /// The background tasks as last told (`background`).
    var background: [BackgroundTaskInfo] = []
    /// What `task_started` and `task_progress` said of each task.
    var tasksSeen = RecentMap<ClaudeTaskMeta>(limit: maxTrackedTasks)
    /// When a token-only change of the background list last went out.
    var lastTokenReport: Date?
    /// A token-only change is held until `tokenReportInterval` has passed.
    var tokensHeld = false
    private var queued: [UUID] = []
    private var replayed = RecentMap<Bool>(limit: maxTrackedMessages)
    var openApprovals: [String] = []
    var calls = RecentMap<PendingCall>(limit: maxPendingCalls)
    var texts = RecentMap<TextBlocks>(limit: maxTrackedMessages)
    var plan = ClaudePlan()
    /// The main thread's message that is streaming now (from its `message_start` to its
    /// `message_stop`, or the turn's `result`): where a delta without a message id belongs.
    var streamingMessage: String?

    /// `ourMessageIds` says whether a `uuid` is one Octopod chose for a message it sent.
    init(sessionId: String, ourMessageIds: @escaping @Sendable (UUID) -> Bool) {
        self.sessionId = sessionId
        self.ourMessageIds = ourMessageIds
    }

    /// The session already announced `ready` (from the `initialize` reply) for `conversation`
    /// with this model: the first `system/init` is then no `ready` unless it names another
    /// conversation, and a different model goes out as `metrics`.
    mutating func readyAnnounced(model announced: String?, conversation launched: String) {
        isReady = true
        conversation = launched
        model = announced.flatMap { LaunchRecord.isSafeOption($0) ? $0 : nil }
    }

    /// Lines are missing before the next one (a gap in a journal, on restore). A delta that
    /// names no message then belongs to none until the next `message_start`.
    mutating func skipped() {
        streamingMessage = nil
    }

    /// True while the CLI holds a message of ours that it has not started on.
    var hasQueuedInputs: Bool { !queued.isEmpty }

    /// The CLI gave a queued message back (it was cancelled): it is no longer queued, so the
    /// end of an interrupted turn does not report it dropped a second time.
    mutating func dequeued(_ id: UUID) {
        queued.removeAll { $0 == id }
    }

    /// The events one line means, in order. Nothing follows `processEnded`. A held token-only
    /// change of the background list goes out after them once its interval has passed.
    mutating func map(_ inbound: ClaudeInbound, at now: Date) -> [AgentEvent] {
        guard !hasEnded else { return [] }
        let events = mapLine(inbound, at: now)
        return events + heldTokens(after: events, at: now)
    }

    private mutating func mapLine(_ inbound: ClaudeInbound, at now: Date) -> [AgentEvent] {
        switch inbound {
        case .systemInit(let initial): return turnStarted(initial, at: now)
        case .assistant(let message): return assistant(message, at: now)
        case .user(let message): return user(message, at: now)
        case .streamEvent(let event): return streamed(event)
        case .result(let result): return turnEnded(result)
        case .controlRequest(let id, let request): return approval(id: id, request)
        case .controlCancel(let id): return withdraw(id)
        case .commandLifecycle(let uuid, let state): return lifecycle(uuid, state)
        case .rateLimit(let event):
            let updated = ClaudeUsage.limits(event, previous: limits, at: now)
            limits = updated
            return [.limits(updated)]
        case .system(let subtype, let body): return system(subtype, body, at: now)
        case .authStatus(let isAuthenticating, let error):
            return isAuthenticating || error != nil ? [.notice(.authRequired)] : []
        case .controlResponse, .unknown: return []
        }
    }

    /// The process is gone: every open request is withdrawn, what was still queued is dropped,
    /// the turn ends interrupted, and `exited` is the last event.
    mutating func processEnded(_ exit: AgentExit, at now: Date) -> [AgentEvent] {
        guard !hasEnded else { return [] }
        hasEnded = true
        var events = openApprovals.map { AgentEvent.approvalCancelled(AgentRequestID(raw: $0)) }
        events += queued.map { .inputState(clientId: $0, .dropped) }
        if turnIsRunning {
            events.append(.turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: startedByAgent)))
        }
        if !background.isEmpty {
            events.append(.background([]))
        }
        turnIsRunning = false
        let tail = TextSanitizer.multiline(exit.stderrTail, maxBytes: Self.maxStderrBytes)
        return events + [.exited(AgentExit(
            status: exit.status, signal: exit.signal, reason: exit.reason, stderrTail: tail, lost: exit.lost))]
    }

    // MARK: Turns

    /// `system/init` opens a turn. The first one is also `ready`, and so is one that names
    /// another conversation than the one before it; a later one reports the model and the
    /// MCP servers only when they changed.
    private mutating func turnStarted(_ initial: ClaudeInit, at now: Date) -> [AgentEvent] {
        var events: [AgentEvent] = []
        if initial.apiKeySource != Self.subscriptionKeySource {
            events.append(.notice(.warning(Self.apiKeyWarning)))
        }
        lastCwd = initial.cwd.flatMap { Self.isPlainAbsolutePath($0) ? $0 : nil }
        if !turnIsRunning {
            turnIsRunning = true
            startedByAgent = agentWake
            agentWake = false
            turnHasOutput = false
            turnFailure = nil
            events.append(.turnStarted(id: nil))
        }
        let named = initial.model.flatMap { LaunchRecord.isSafeOption($0) ? $0 : nil }
        let moved = conversation.map { $0.lowercased() != initial.sessionId.lowercased() } ?? false
        conversation = initial.sessionId
        if !isReady {
            isReady = true
            model = named
            events.append(.ready(ready(initial)))
        } else if moved {
            // `/clear`: the process goes on with a new conversation, which `ready` names.
            model = named ?? model
            // The new conversation's context is empty until a turn says otherwise.
            let emptied = SessionMetrics(model: model, contextUsedPercent: 0, costUSD: metrics?.costUSD)
            metrics = emptied
            // The row's id is the new conversation's, so the same init read again (from a
            // journal) is the same row.
            let id = "\(Self.noticeIdPrefix)conversation:\(initial.sessionId.lowercased())"
            let row = TimelineItem(id: id, at: now, kind: .notice(text: Self.newConversationText))
            events += [.ready(ready(initial)), .item(row), .metrics(emptied)]
        } else if let named, named != model {
            model = named
            let updated = SessionMetrics(model: named, contextUsedPercent: metrics?.contextUsedPercent, costUSD: metrics?.costUSD)
            metrics = updated
            events.append(.metrics(updated))
        }
        let listed = Self.serverList(initial.mcpServers)
        if listed != servers {
            servers = listed
            events.append(.mcp(listed))
        }
        return events
    }

    private func ready(_ initial: ClaudeInit) -> AgentReady {
        let mode: PermissionMode = switch initial.permissionMode {
        case "acceptEdits": .acceptEdits
        case "plan": .plan
        case "bypassPermissions": .bypass
        default: .rules
        }
        let kind = subscription.map { TextSanitizer.plain($0, maxLength: Self.maxSubscriptionLength) }
        return AgentReady(
            conversationId: initial.sessionId, model: model, mode: mode,
            cliVersion: initial.version.flatMap { LaunchRecord.isSafeOption($0) ? $0 : nil }, subscription: kind)
    }

    /// `result` closes the turn. An interrupted turn drops what was still queued.
    private mutating func turnEnded(_ result: ClaudeResult) -> [AgentEvent] {
        let updated = ClaudeUsage.metrics(result, model: model, previous: metrics)
        metrics = updated
        streamingMessage = nil
        guard turnIsRunning else { return [.metrics(updated)] }
        turnIsRunning = false
        // A background subagent goes on after the turn: its calls still get their results.
        calls.keep { $0.parentToolUseId != nil }
        let outcome = outcome(of: result)
        var events: [AgentEvent] = []
        if outcome == .interrupted {
            events = queued.map { .inputState(clientId: $0, .dropped) }
            queued = []
        }
        return events + [.metrics(updated), .turnEnded(TurnEnd(outcome: outcome, startedByAgent: startedByAgent))]
    }

    /// The CLI measured the context (`get_context_usage`): the share replaces the last one
    /// and goes out with the model and cost already known.
    mutating func contextMeasured(_ percent: Double) -> [AgentEvent] {
        let updated = SessionMetrics(model: model, contextUsedPercent: percent, costUSD: metrics?.costUSD)
        metrics = updated
        return [.metrics(updated)]
    }

    private func outcome(of result: ClaudeResult) -> TurnEnd.Outcome {
        if result.subtype == "success", !result.isError { return .completed }
        let said = TextSanitizer.plain(
            String((result.text ?? "").prefix(4 * Self.maxFailureLength)), maxLength: Self.maxFailureLength)
        let message = said.isEmpty ? result.subtype : said
        if let turnFailure { return .failed(turnFailure, message) }
        return result.subtype == Self.interruptedSubtype ? .interrupted : .failed(.other, message)
    }

    // MARK: Our own messages

    private mutating func lifecycle(_ uuid: UUID, _ state: String) -> [AgentEvent] {
        guard ourMessageIds(uuid) else { return [] }
        switch state {
        case "queued":
            queued.removeAll { $0 == uuid }
            queued.append(uuid)
            if queued.count > Self.maxQueuedInputs { queued.removeFirst() }
            return [.inputState(clientId: uuid, .queued)]
        case "started":
            queued.removeAll { $0 == uuid }
            userSpoke()
            return [.inputState(clientId: uuid, .delivered)]
        default:
            return []
        }
    }

    /// A `user` line: tool results, or a message of ours echoed back (shown once). Anything
    /// else the CLI injects (notifications, command output, a subagent's prompt) is not shown.
    private mutating func user(_ message: ClaudeMessage, at now: Date) -> [AgentEvent] {
        if let results = toolResults(message, at: now) { return results }
        guard let uuid = message.uuid.flatMap(UUID.init(uuidString:)), ourMessageIds(uuid) else { return [] }
        let id = uuid.uuidString.lowercased()
        let seen = replayed.remove(id) != nil
        replayed.set(id, true)
        guard !seen else { return [] }
        userSpoke()
        let texts = message.content.compactMap { block -> String? in
            if case .text(let text) = block { text } else { nil }
        }
        let raw = texts.isEmpty && message.content.contains(.image) ? ClaudeToolResult.imagePlaceholder : texts.joined(separator: "\n")
        let text = TextSanitizer.multiline(raw, maxBytes: Self.maxUserTextBytes)
        return text.isEmpty ? [] : [.item(TimelineItem(id: id, at: now, kind: .userMessage(text: text)))]
    }

    /// A message of ours arrived: no wake-up is pending, and a turn that has said nothing
    /// yet began with it.
    private mutating func userSpoke() {
        agentWake = false
        if !turnHasOutput { startedByAgent = false }
    }

    // MARK: System lines

    private mutating func system(_ subtype: String, _ body: JSONValue, at now: Date) -> [AgentEvent] {
        switch subtype {
        case "status": return body["status"] == .string("compacting") ? [.notice(.compacting)] : []
        case "compact_boundary": return compacted(body, at: now)
        case "background_tasks_changed":
            background = dated(Self.taskList(body["tasks"]), at: now)
            return [.background(background)]
        case "task_started": return taskStarted(body, at: now)
        case "task_progress": return taskProgressed(body, at: now)
        case "task_notification": return taskEnded(ClaudeWireRead.identifier(body["task_id"]))
        case "hook_response": return Self.hookNotice(body)
        default: return []
        }
    }

    private func compacted(_ body: JSONValue, at now: Date) -> [AgentEvent] {
        let metadata = body["compact_metadata"]
        var summary: String?
        if let before = ClaudeWireRead.integer(metadata?["pre_tokens"]), let after = ClaudeWireRead.integer(metadata?["post_tokens"]),
           before >= 0, after >= 0 {
            summary = "\(before) → \(after) tokens"
        }
        let text = summary.map { "\(Self.compactedText) (\($0))" } ?? Self.compactedText
        let row = TimelineItem(id: Self.noticeId(of: body), at: now, kind: .notice(text: text))
        return [.notice(.compacted(summary)), .item(row)]
    }

    /// A notice row's id comes from its line alone, so a host that reads the same line again
    /// (from a journal, with or without the lines before it) gives the row the same id. It is
    /// the line's `uuid`, or without one a digest (FNV-1a) of the whole line. Two lines
    /// without a `uuid` that are alike in every member therefore share one row.
    static func noticeId(of body: JSONValue) -> String {
        if let uuid = ClaudeWireRead.uuid(body["uuid"]) { return noticeIdPrefix + uuid.lowercased() }
        var digest: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in ClaudeJSONWriter.text(body).utf8 {
            digest = (digest ^ UInt64(byte)) &* 0x100_0000_01b3
        }
        let hex = String(digest, radix: 16)
        return noticeIdPrefix + String(repeating: "0", count: 16 - hex.count) + hex
    }

    /// A task ended. One that ran in the background, or any while no turn runs, wakes the
    /// agent: the turn that follows is its own. A notification that names no task says nothing.
    private mutating func taskEnded(_ id: String?) -> [AgentEvent] {
        guard let id else { return [] }
        let wasBackground = background.contains { $0.id == id }
        if wasBackground || !turnIsRunning { agentWake = true }
        guard wasBackground else { return [] }
        background.removeAll { $0.id == id }
        return [.background(background)]
    }

    /// A hook that failed, as a warning code and the hook's name. Never its output: that may
    /// hold anything, and it is not conversation text.
    private static func hookNotice(_ body: JSONValue) -> [AgentEvent] {
        let failed = body["outcome"] == .string("error") || (ClaudeWireRead.number(body["exit_code"]) ?? 0) != 0
        guard failed else { return [] }
        let name = TextSanitizer.plain(
            String((body["hook_name"]?.stringValue ?? "").prefix(4 * maxHookNameLength)), maxLength: maxHookNameLength)
        return [.notice(.warning(name.isEmpty ? hookWarning : "\(hookWarning): \(name)"))]
    }

    // MARK: Reading

    /// True when `text` is non-empty, has no hidden character and fits `maxLength`: it can be
    /// shown, and sent back, exactly as it is.
    static func isClean(_ text: String, maxLength: Int) -> Bool {
        let shown = TextSanitizer.reveal(text, maxLength: maxLength)
        return !text.isEmpty && !shown.hadHiddenCharacters && !shown.truncated
    }

    /// An absolute path with nothing hidden in it and no `.` or `..` component.
    private static func isPlainAbsolutePath(_ path: String) -> Bool {
        path.hasPrefix("/") && isClean(path, maxLength: maxPathLength)
            && !path.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }

    private static func serverList(_ states: [ClaudeMcpServerState]) -> [McpServerInfo] {
        var seen: Set<String> = []
        return states.prefix(maxServers).compactMap { server in
            let name = TextSanitizer.plain(server.name, maxLength: maxNameLength)
            guard !name.isEmpty, seen.insert(name).inserted else { return nil }
            return McpServerInfo(name: name, state: serverState(server.status), toolCount: nil)
        }
    }

    /// The names of the servers the last `system/init` listed.
    var serverNames: [String] {
        (servers ?? []).map(\.name)
    }

    /// A server's state from the CLI's word for it. A word Octopod does not know is `unknown`.
    static func serverState(_ status: String) -> McpServerInfo.State {
        switch status {
        case "connected": .connected
        case "pending": .pending
        case "failed": .failed
        case "needs-auth": .needsAuth
        case "disabled": .disabled
        default: .unknown
        }
    }

    private static func taskList(_ value: JSONValue?) -> [BackgroundTaskInfo] {
        var seen: Set<String> = []
        return ClaudeWireRead.list(value, max: BackgroundTaskInfo.maxTasks) { task in
            guard let id = ClaudeWireRead.identifier(task["task_id"]), seen.insert(id).inserted else { return nil }
            let kind: BackgroundTaskInfo.Kind = switch task["task_type"]?.stringValue {
            case "local_bash": .shell
            case "local_agent": .agent
            default: .unknown
            }
            let described = String((task["description"]?.stringValue ?? "").prefix(4 * maxTaskSummaryLength))
            return BackgroundTaskInfo(
                id: id, kind: kind, summary: TextSanitizer.plain(described, maxLength: maxTaskSummaryLength),
                toolUseId: ClaudeWireRead.identifier(task["tool_use_id"]))
        }
    }
}

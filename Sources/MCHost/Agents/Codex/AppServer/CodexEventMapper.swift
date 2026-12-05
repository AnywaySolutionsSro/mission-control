import Foundation
import MCProtocol

/// Turns the decoded messages of one `codex app-server` into `AgentEvent`s (spec §4.3).
/// Pure: one per session, fed in order, with the clock passed in.
///
/// Every message is the agent's, so nothing reaches an event as it came:
/// - Text is cleaned (`CodexShown`: escape sequences, bidi and other hidden scalars) and
///   bounded. Two things pass as sent: a streamed message delta, which `LiveTimeline`
///   cleans once joined (an escape sequence may span two deltas), and the input of an
///   approval, which the rules read and the card shows with nothing hidden.
/// - An item id is 1 to 128 ASCII letters, digits, `.`, `_` and `-`, and never starts with
///   `octopod-` (the host's own rows). The first kind of row an id is used for is the only
///   one it is ever used for: a later item with that id and another type is dropped.
/// - Every table is bounded. Past a bound the oldest entry goes (a running tool call is
///   then closed as failed) or the newcomer is not kept.
///
/// Only this session's thread is shown: once `threadOpened` named it, a notification that
/// names another thread (a subagent's) is skipped, except a spawned subagent's token report,
/// which shows on its spawn call. A request is surfaced whatever thread it names, because
/// nothing else would answer it.
///
/// A turn runs from `turn/started` to `turn/completed`. When a turn or the process ends,
/// every tool call still running is closed as failed and every open request is withdrawn.
struct CodexEventMapper: Sendable {
    static let maxTrackedItems = 4_096
    static let maxRunningItems = 256
    static let maxPatches = 64
    static let maxOpenRequests = 64
    static let maxServers = 128
    /// Subagent threads whose spawn call is remembered, for their token reports.
    static let maxSpawnedAgents = 64
    static let maxDelivered = 256
    static let maxFailureLength = 300
    static let maxWarningLength = 300
    static let maxSubscriptionLength = 64
    static let maxServerNameLength = 128
    static let maxStderrBytes = 16 << 10
    /// What a failed turn says when Codex gave no message.
    static let failedTurnText = "The turn failed"
    /// `AgentNotice.warning` codes for a hook run, not text for a reader: `hook-failed: stop`.
    static let hookWarningPrefix = "hook-"
    static let hookTroubles: Set = ["failed", "blocked", "stopped"]
    static let hookEvents: Set = [
        "preModelRequest", "postModelRequest", "preToolUse", "permissionRequest", "postToolUse", "preCompact", "postCompact",
        "sessionStart", "sessionEnd", "userPromptSubmit", "subagentStart", "subagentStop", "stop", "interrupt",
    ]

    /// Why the running turn will fail, from an `error` notification or the turn's own error.
    struct TurnFailure: Sendable {
        let kind: TurnEnd.FailureKind
        let message: String
    }

    /// The thread `threadOpened` read. Until then every thread's notifications are shown.
    private(set) var threadId: String?
    /// The turn that runs now: what `turn/steer` and `turn/interrupt` must name.
    private(set) var activeTurnId: String?
    /// The thread's model, as last reported: `turn/start` must carry it.
    private(set) var model: String?
    private var hasEnded = false
    private var failure: TurnFailure?
    private var compactionSaid = false
    private var limits: AgentLimits?
    /// The last window of each slot: `account/rateLimits/updated` may name only one.
    private var rateWindows: [String: JSONValue] = [:]
    /// The MCP servers as last published, for the catalog and `mcpList`.
    private(set) var servers: [McpServerInfo] = []
    /// True while `history` runs: rows are returned even when unchanged, and nothing is said.
    var readingHistory = false
    var seen = CodexRecentTable<ItemMark>(limit: maxTrackedItems)
    var running = CodexRecentTable<RunningCall>(limit: maxRunningItems)
    var patches = CodexRecentTable<Patch>(limit: maxPatches)
    var plans = CodexRecentTable<PlanStream>(limit: maxPlanStreams)
    var delivered = CodexRecentTable<Bool>(limit: maxDelivered)
    /// By subagent thread: the `spawnAgent` call that started it (`CodexSpawn`).
    var spawned = CodexRecentTable<CodexSpawn>(limit: maxSpawnedAgents)
    var open: [OpenRequest] = []
    /// Refusals the session has not written yet (`takeReplies`).
    var replies: [JSONRPCMessage] = []

    /// `sessionId` is Octopod's id for the session. The mapper keeps nothing of it: its
    /// events carry no session, and the engine knows which session's driver sent them.
    init(sessionId _: String) {}

    /// The events one message means, in order. A response is the session's to correlate and
    /// maps to nothing. Nothing follows `processEnded`.
    mutating func map(_ message: JSONRPCMessage, at now: Date) -> [AgentEvent] {
        guard !hasEnded else { return [] }
        switch message {
        case .notification(let method, let params): return notification(method, params, at: now)
        case .request(let id, let method, let params): return requested(id: id, method: method, params: params)
        case .result, .error: return []
        }
    }

    /// The process is gone: every running tool call fails, every open request is withdrawn,
    /// the turn ends interrupted, and `exited` is the last event.
    mutating func processEnded(_ exit: AgentExit, at now: Date) -> [AgentEvent] {
        guard !hasEnded else { return [] }
        hasEnded = true
        var events = closeRunning() + withdraw { _ in true }
        if activeTurnId != nil {
            activeTurnId = nil
            events.append(.turnEnded(TurnEnd(outcome: .interrupted, startedByAgent: false)))
        }
        let tail = CodexShown.tail(exit.stderrTail, maxBytes: Self.maxStderrBytes)
        return events + [.exited(AgentExit(status: exit.status, signal: exit.signal, reason: exit.reason, stderrTail: tail, lost: exit.lost))]
    }

    /// The result of `thread/start` or `thread/resume`: `ready` and `metrics`. Nothing when
    /// the thread's id is not a UUID, which is what Codex names a thread: the id later
    /// reaches `codex resume` and file paths, so the session must not start on another shape.
    mutating func threadOpened(_ result: JSONValue, mode: PermissionMode, subscription: String?) -> [AgentEvent] {
        guard !hasEnded, let id = WireField.string(result["thread"], "id"), Self.isThreadId(id) else { return [] }
        threadId = id
        model = (WireField.string(result, "model") ?? WireField.string(result["thread"], "model")).flatMap(Self.option)
        let ready = AgentReady(
            conversationId: id, model: model, mode: mode, cliVersion: WireField.string(result["thread"], "cliVersion").flatMap(Self.option),
            subscription: subscription.map { TextSanitizer.plain($0, maxLength: Self.maxSubscriptionLength) })
        return [.ready(ready), .metrics(SessionMetrics(model: model, contextUsedPercent: nil, costUSD: nil))]
    }

    /// A rate-limit snapshot, from `account/rateLimits/updated` or the session's one read at
    /// the start. A window the snapshot leaves out keeps its last reading.
    mutating func limitsReported(_ snapshot: JSONValue?, at now: Date) -> [AgentEvent] {
        guard !hasEnded else { return [] }
        for slot in CodexUsage.slots {
            if let window = WireField.value(snapshot, slot) { rateWindows[slot] = window }
        }
        var merged = rateWindows
        merged[CodexUsage.reachedKey] = snapshot?[CodexUsage.reachedKey]
        guard let updated = CodexUsage.limits(.object(merged), at: now) else { return [] }
        limits = updated
        return [.limits(updated)]
    }

    /// The entries of `mcpServerStatus/list`: the whole set of servers. When they are only
    /// part of it (`partial`: Codex has more pages), the servers known before and not
    /// listed here are kept as they were.
    mutating func serversListed(_ entries: [JSONValue], partial: Bool = false) -> [AgentEvent] {
        guard !hasEnded else { return [] }
        var names: Set<String> = []
        let known = servers.reduce(into: [String: McpServerInfo.State]()) { $0[$1.name] = $1.state }
        let listed = entries.prefix(Self.maxServers).compactMap { entry -> McpServerInfo? in
            let known = known[Self.serverName(entry)]
            let tools: Int? = if case .object(let all)? = entry["tools"] { all.count } else { nil }
            guard let server = Self.server(entry, state: Self.listedState(entry, known: known), toolCount: tools),
                  names.insert(server.name).inserted
            else { return nil }
            return server
        }
        let kept = partial ? servers.filter { !names.contains($0.name) } : []
        return publish(Array((listed + kept).prefix(Self.maxServers)))
    }

    // MARK: Notifications

    private mutating func notification(_ method: String, _ params: JSONValue, at now: Date) -> [AgentEvent] {
        if method == "serverRequest/resolved" { return resolved(params) }
        guard concernsThisThread(params) else {
            return method == "thread/tokenUsage/updated" ? subagentTokens(params) : []
        }
        switch method {
        case "turn/started": return turnStarted(params)
        case "turn/completed": return turnCompleted(params, at: now)
        case "item/started": return itemReported(params, final: false, at: now)
        case "item/completed": return itemReported(params, final: true, at: now)
        case "item/agentMessage/delta": return messageGrew(params)
        case "item/plan/delta": return planGrew(params, at: now)
        case "item/commandExecution/outputDelta": return outputGrew(params, at: now)
        case "turn/plan/updated": return planUpdated(params, at: now)
        case "turn/diff/updated": return diffUpdated(params)
        case "thread/tokenUsage/updated": return tokensUsed(params)
        case "account/rateLimits/updated": return limitsReported(params["rateLimits"], at: now)
        case "mcpServer/startupStatus/updated": return serverChanged(params)
        case "error": return failed(params, at: now)
        case "thread/compacted": return compacted()
        case "model/rerouted": return rerouted(params)
        case "warning", "guardianWarning": return warned(params["message"])
        case "configWarning": return warned(params["summary"])
        case "hook/completed": return hookEnded(params)
        // `hook/started` says nothing; deprecation notices, realtime, fs and remote control are not shown.
        default: return []
        }
    }

    /// False only when the session's thread is known and the notification names another one.
    private func concernsThisThread(_ params: JSONValue) -> Bool {
        guard let threadId, let named = WireField.id(params, "threadId") else { return true }
        return named == threadId
    }

    // MARK: Turns

    /// A turn that starts while another still runs ends that one as interrupted first.
    private mutating func turnStarted(_ params: JSONValue) -> [AgentEvent] {
        guard let id = WireField.id(params["turn"], "id"), Self.isItemId(id), id != activeTurnId else { return [] }
        let events = activeTurnId == nil ? [] : endTurn(.interrupted)
        activeTurnId = id
        // An error reported between turns is not this turn's.
        failure = nil
        compactionSaid = false
        return events + [.turnStarted(id: id)]
    }

    /// Only the running turn's end is an end: a stale or unreadable id changes nothing.
    private mutating func turnCompleted(_ params: JSONValue, at now: Date) -> [AgentEvent] {
        let turn = params["turn"]
        guard let active = activeTurnId, WireField.id(turn, "id") == active else { return [] }
        switch WireField.string(turn, "status") {
        case "completed": return endTurn(.completed)
        case "failed":
            let said = WireField.value(turn, "error").map { note($0, at: now) } ?? []
            let message = failure.flatMap { $0.message.isEmpty ? nil : $0.message } ?? Self.failedTurnText
            return said + endTurn(.failed(failure?.kind ?? .other, message))
        default: return endTurn(.interrupted)
        }
    }

    /// Closes the turn: running tool calls fail, the turn's open requests are withdrawn.
    private mutating func endTurn(_ outcome: TurnEnd.Outcome) -> [AgentEvent] {
        let turn = activeTurnId
        activeTurnId = nil
        failure = nil
        compactionSaid = false
        plans.removeAll()
        patches.removeAll()
        return closeRunning() + withdraw { $0.turnId == turn } + [.turnEnded(TurnEnd(outcome: outcome, startedByAgent: false))]
    }

    /// An `error` notification. One Codex will retry by itself is not a failure.
    private mutating func failed(_ params: JSONValue, at now: Date) -> [AgentEvent] {
        guard WireField.bool(params, "willRetry") != true, let error = WireField.value(params, "error") else { return [] }
        return note(error, at: now)
    }

    /// Remembers why the turn fails and says so once per kind: a sign-in notice, or the
    /// limits as used up.
    private mutating func note(_ error: JSONValue, at now: Date) -> [AgentEvent] {
        let kind: TurnEnd.FailureKind = switch WireField.string(error, "codexErrorInfo") {
        case "unauthorized": .auth
        case "usageLimitExceeded": .usageLimit
        case "contextWindowExceeded": .context
        default: .other
        }
        let said = failure?.kind
        let text = CodexShown.line(WireField.string(error, "message") ?? "", maxLength: Self.maxFailureLength)
        failure = TurnFailure(kind: kind, message: text.isEmpty ? failure?.message ?? "" : text)
        guard kind != said else { return [] }
        switch kind {
        case .auth: return [.notice(.authRequired)]
        case .usageLimit:
            let updated = AgentLimits(windows: limits?.windows ?? [], rejected: true, observedAt: now)
            limits = updated
            return [.limits(updated)]
        case .context, .other: return []
        }
    }

    // MARK: Usage, servers and notices

    private func tokensUsed(_ params: JSONValue) -> [AgentEvent] {
        guard let usage = params["tokenUsage"], let metrics = CodexUsage.metrics(tokenUsage: usage, model: model) else { return [] }
        return [.metrics(metrics)]
    }

    private mutating func serverChanged(_ params: JSONValue) -> [AgentEvent] {
        let state: McpServerInfo.State = switch WireField.string(params, "status") {
        case "starting": .pending
        case "ready": .connected
        case "failed": .failed
        case "cancelled": .disabled
        default: .unknown
        }
        guard let reported = Self.server(params, state: state, toolCount: nil) else { return [] }
        var updated = servers
        if let index = updated.firstIndex(where: { $0.name == reported.name }) {
            updated[index] = McpServerInfo(name: reported.name, state: state, toolCount: updated[index].toolCount)
        } else if updated.count < Self.maxServers {
            updated.append(reported)
        }
        return publish(updated)
    }

    /// The servers as a level: the whole set, and only when it changed.
    private mutating func publish(_ updated: [McpServerInfo]) -> [AgentEvent] {
        guard updated != servers else { return [] }
        servers = updated
        return [.mcp(updated)]
    }

    /// The server's name when it can be shown exactly as it came, else empty: a name that
    /// cleaning would change could then read as another server's.
    private static func serverName(_ value: JSONValue) -> String {
        WireField.string(value, "name").flatMap { isServerName($0) ? $0 : nil } ?? ""
    }

    /// Not empty, at most `maxServerNameLength`, one line, nothing hidden.
    static func isServerName(_ name: String) -> Bool {
        name.utf8.count <= 4 * maxServerNameLength && CodexShown.isClean(name, maxLength: maxServerNameLength)
    }

    private static func server(_ value: JSONValue, state: McpServerInfo.State, toolCount: Int?) -> McpServerInfo? {
        let name = serverName(value)
        return name.isEmpty ? nil : McpServerInfo(name: name, state: state, toolCount: toolCount)
    }

    /// A listed server's state: how it runs when the list says so, else whether it lacks a
    /// sign-in, else what its start last reported.
    private static func listedState(_ entry: JSONValue, known: McpServerInfo.State?) -> McpServerInfo.State {
        switch WireField.string(entry, "runtimeStatus") {
        case "notStarted", "starting": return .pending
        case "connected": return .connected
        case "authenticationRequired": return .needsAuth
        case "failed": return .failed
        case "cancelled", "disabled": return .disabled
        default: return WireField.string(entry, "authStatus") == "notLoggedIn" ? .needsAuth : known ?? .unknown
        }
    }

    /// The conversation was compacted: said once per turn, whether Codex reports it as an
    /// item, as `thread/compacted`, or as both.
    mutating func compacted() -> [AgentEvent] {
        guard !compactionSaid else { return [] }
        compactionSaid = true
        return [.notice(.compacted(nil))]
    }

    private mutating func rerouted(_ params: JSONValue) -> [AgentEvent] {
        guard let to = WireField.string(params, "toModel").flatMap(Self.option) else { return [] }
        model = to
        return [.notice(.modelRerouted(to))]
    }

    private func warned(_ text: JSONValue?) -> [AgentEvent] {
        let shown = CodexShown.line(text?.stringValue ?? "", maxLength: Self.maxWarningLength)
        return shown.isEmpty ? [] : [.notice(.warning(shown))]
    }

    /// A hook run that failed, was blocked or stopped the turn, as a warning code and the
    /// hook's event. Never its output: that may hold anything, and it is not conversation text.
    private func hookEnded(_ params: JSONValue) -> [AgentEvent] {
        let run = params["run"]
        guard let status = WireField.string(run, "status"), Self.hookTroubles.contains(status) else { return [] }
        let code = Self.hookWarningPrefix + status
        let event = WireField.string(run, "eventName").flatMap { Self.hookEvents.contains($0) ? $0 : nil }
        return [.notice(.warning(event.map { "\(code): \($0)" } ?? code))]
    }

    // MARK: Reading

    /// Codex names a thread with a UUID, and nothing else is a thread id.
    static func isThreadId(_ id: String) -> Bool {
        id.utf8.count == 36 && UUID(uuidString: id) != nil
    }

    /// A model or version name that is safe as an option and to show, else `nil`.
    private static func option(_ value: String) -> String? {
        LaunchRecord.isSafeOption(value) ? value : nil
    }
}

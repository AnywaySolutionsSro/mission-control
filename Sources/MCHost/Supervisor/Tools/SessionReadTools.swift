import Foundation
import MCProtocol

/// One session's live state as the engine holds it (`SupervisorAppAccess.sessionState`):
/// the session as clients see it, its MCP servers, the approvals it waits on, whether its
/// agent's sign-in ended, the models its catalog lists and the effort it was launched with.
public struct SupervisorSessionState: Sendable, Equatable {
    public let session: SessionInfo
    public let mcp: [McpServerInfo]
    public let pendingApprovals: Int
    public let needsLogin: Bool
    public let models: [String]
    public let effort: String?

    public init(
        session: SessionInfo, mcp: [McpServerInfo], pendingApprovals: Int, needsLogin: Bool, models: [String], effort: String?
    ) {
        self.session = session
        self.mcp = mcp
        self.pendingApprovals = pendingApprovals
        self.needsLogin = needsLogin
        self.models = models
        self.effort = effort
    }
}

/// Read tools over what a session is doing now and over the agents' CLIs: `session_state`,
/// `session_activity` and `agent_status`. Chat runs (the Thread and the supervisor panel)
/// and the doctor. They read through `SupervisorAppAccess`, which answers from what the engine
/// already holds; nothing here sends a session input or changes it.
///
/// Every line is made by the host. The values in it (names, models, commands, notices) were
/// written by agents or CLIs: each is cleaned to one line and bounded, the free text of a
/// line comes after the host's own fields and is quoted where it could pass for one, an item
/// that looks like it holds a credential is withheld (`touchesSecrets`), and the agent fences
/// the whole answer as untrusted.
enum SessionReadTools {
    static let sessionState = "session_state"
    static let sessionActivity = "session_activity"
    static let agentStatus = "agent_status"

    /// Items `session_activity` lists at most, and the bytes of its answer.
    static let maxActivity = 40, maxActivityBytes = 12 << 10
    /// Bytes of a `session_state` answer.
    static let maxStateBytes = 4 << 10
    /// Bytes of an `agent_status` answer.
    static let maxAgentsBytes = 1 << 10
    /// Bytes kept of one name (a session, a tool, a server, a model, an id).
    static let maxNameBytes = 120
    /// Bytes kept of one command, summary, notice or reason.
    static let maxSummaryBytes = 300
    /// Background tasks, servers, models and agents listed at most.
    static let maxListed = 64
    static let withheld = "(withheld: it touches secrets)"

    static let group = SupervisorToolGroup(
        name: "sessions", tools: all,
        guidance: "Use \(sessionState) and \(sessionActivity) to see what a session is doing now.")

    private static let sessionId = SupervisorTool.string("A session id from list_sessions")

    static let all: [SupervisorTool] = [
        tool(
            sessionState,
            "A session's state now: status, agent, drive, mode, model, context, cost, background tasks, MCP servers, "
                + "waiting approvals and sign-in.",
            ["sessionId": sessionId], required: ["sessionId"]
        ) { input, context in
            guard let session = AppReadTools.session(input, context), let state = await context.app.sessionState(session.id) else {
                return .failure(AppReadTools.unknownSession)
            }
            return .success(describe(state))
        },
        tool(
            sessionActivity, "A session's latest tool calls and notices, oldest first: time, tool and its command or file. No output.",
            ["sessionId": sessionId, "limit": SupervisorTool.integer("1 to 40, 40 by default")], required: ["sessionId"]
        ) { input, context in
            guard let session = AppReadTools.session(input, context) else { return .failure(AppReadTools.unknownSession) }
            let limit = min(max(ProjectReadTools.int(input["limit"]) ?? maxActivity, 1), maxActivity)
            return .success(describe(activity: await context.app.sessionActivity(session.id, limit)))
        },
        tool(agentStatus, "The agents' CLIs on the Studio: version, whether Octopod can use it, and sign-in.") { _, context in
            .success(describe(agents: await context.app.agents()))
        },
    ]

    private static func tool(
        _ name: String, _ description: String, _ properties: [String: JSONValue] = [:], required: [String] = [],
        _ run: @escaping @Sendable (JSONValue, ToolContext) async -> Result<String, ToolRefusal>
    ) -> SupervisorTool {
        SupervisorTool(
            name: name, description: description, inputSchema: SupervisorTool.schema(properties, required: required),
            kinds: [.chat, .doctor], needsProject: false, handler: .read(run))
    }

    // MARK: - State

    /// The session's state as host lines, at most `maxStateBytes`: status, agent, drive and
    /// the quoted name; mode, model, effort, context and cost; then, each only when there is
    /// one, the restriction, an ended sign-in, background tasks, MCP servers, listed models
    /// and waiting approvals. Agent-written values are quoted (`quoted`).
    static func describe(_ state: SupervisorSessionState) -> String {
        let session = state.session
        var lines = [
            [session.status.rawValue, session.agent.rawValue, words(session.drive), quoted(session.displayName)].joined(separator: " · "),
            settings(state),
        ]
        if session.restriction == .untrustedFolder { lines.append("untrusted folder: read-only") }
        if state.needsLogin { lines.append("sign-in ended: the agent must be signed in again") }
        if let tasks = session.backgroundTasks, !tasks.isEmpty {
            lines.append("background: " + tasks.prefix(maxListed).map(describe).joined(separator: "; "))
        }
        if !state.mcp.isEmpty {
            lines.append("mcp: " + state.mcp.prefix(maxListed).map { quoted($0.name) + " " + words($0.state) }.joined(separator: ", "))
        }
        if !state.models.isEmpty { lines.append("models: " + state.models.prefix(maxListed).map { quoted($0) }.joined(separator: ", ")) }
        if state.pendingApprovals > 0 { lines.append("pending approvals: \(state.pendingApprovals)") }
        return SupervisorText.bounded(lines.joined(separator: "\n"), maxBytes: maxStateBytes)
    }

    /// `mode: rules · model: "sonnet" · effort "high" · context 62% · cost $1.20`.
    private static func settings(_ state: SupervisorSessionState) -> String {
        let session = state.session
        let model: String = session.model.map { quoted($0) } ?? "default"
        let effort: [String] = state.effort.map { ["effort " + quoted($0)] } ?? []
        let context: String = session.contextUsedPercent.map { String(format: "%.0f%%", $0) } ?? "unknown"
        let cost: String = session.costUSD.map { String(format: "$%.2f", $0) } ?? "unknown"
        let parts: [String] = ["mode: " + session.permissionMode.rawValue, "model: " + model] + effort + ["context " + context, "cost " + cost]
        return parts.joined(separator: " · ")
    }

    private static func describe(_ task: BackgroundTaskInfo) -> String {
        let summary = touchesSecrets(task.summary) ? withheld : quoted(task.summary, maxBytes: maxSummaryBytes)
        return task.kind.rawValue + " " + quoted(task.id) + " " + summary
    }

    private static func words(_ drive: SessionDrive?) -> String {
        switch drive {
        case .structured?: "structured"
        case .terminal?: "open in a terminal"
        case nil: "tmux"
        }
    }

    static func words(_ state: McpServerInfo.State) -> String {
        switch state {
        case .connected: "connected"
        case .pending: "starting"
        case .failed: "failed"
        case .needsAuth: "needs sign-in"
        case .disabled: "disabled"
        case .unknown: "unknown"
        }
    }

    // MARK: - Activity

    /// Whether `item` is activity: a tool call or a notice. Messages are for
    /// `read_session_timeline`; plans and unknown records are left out.
    @Sendable static func isActivity(_ item: TimelineItem) -> Bool {
        switch item.kind {
        case .toolCall, .notice: true
        case .userMessage, .assistantText, .plan, .unknown: false
        }
    }

    /// One line per tool call or notice, oldest first: `12:01 tool "Bash" · "npm test"`, with
    /// ` · running` or ` · failed` for a call that did not succeed, `12:02 notice "Interrupted"`.
    /// Agent text is quoted (`quoted`), so it cannot pose as a status.
    /// A tool's output (`detail`) is never shown. The newest `maxActivity` items that fit in
    /// `maxActivityBytes` are kept; a first line counts the ones left out. Times are
    /// `timeZone`'s hours and minutes.
    static func describe(activity items: [TimelineItem], timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let shown = items.compactMap { describe($0, calendar) }
        guard !shown.isEmpty else { return "(no activity yet)" }
        var kept: [String] = []
        // Room for the host's short "left out" line.
        var budget = maxActivityBytes - 64
        for line in shown.suffix(maxActivity).reversed() {
            budget -= line.utf8.count + 1
            guard budget >= 0 else { break }
            kept.append(line)
        }
        let left = shown.count - kept.count
        return ((left > 0 ? ["… \(left) earlier left out"] : []) + kept.reversed()).joined(separator: "\n")
    }

    private static func describe(_ item: TimelineItem, _ calendar: Calendar) -> String? {
        let time = String(format: "%02d:%02d", calendar.component(.hour, from: item.at), calendar.component(.minute, from: item.at))
        switch item.kind {
        case .toolCall(let call):
            guard !touchesSecrets(call.name + "\n" + call.summary + "\n" + (call.filePath ?? "")) else {
                return time + " tool " + withheld
            }
            let status = switch call.status {
            case .succeeded: ""
            case .running: " · running"
            case .failed: " · failed"
            }
            return time + " tool " + quoted(call.name) + " · " + quoted(call.summary, maxBytes: maxSummaryBytes) + status
        case .notice(let text):
            return time + " notice " + (touchesSecrets(text) ? withheld : quoted(text, maxBytes: maxSummaryBytes))
        case .userMessage, .assistantText, .plan, .unknown:
            return nil
        }
    }

    // MARK: - Agents

    /// One line per agent: its name and version, then whether it is installed and usable
    /// (with the host's reason when not), then whether it is signed in when that is known.
    static func describe(agents: [AgentStatus]) -> String {
        guard !agents.isEmpty else { return "(the agents have not been checked yet)" }
        let lines = agents.prefix(maxListed).map { status -> String in
            let name = status.agent.rawValue
            guard status.installed else { return name + " · not installed" }
            var parts = [name + " " + (status.version.map(line) ?? "version unknown")]
            parts.append(status.usable ? "usable" : "not usable" + (status.unusableReason.map { ": " + summaryLine($0) } ?? ""))
            if let signedIn = status.loggedIn { parts.append(signedIn ? "signed in" : "not signed in") }
            return parts.joined(separator: " · ")
        }
        return SupervisorText.bounded(lines.joined(separator: "\n"), maxBytes: maxAgentsBytes)
    }

    // MARK: - Secrets

    /// Whether `raw` looks like it holds a credential, read as it is and as it would be shown
    /// (cleaned to one line, so a hidden or private-use scalar cannot split a word):
    /// `SupervisorContext.isSecretRelated(text:)` (the words and shapes the approvals use), or
    /// the doctor's redaction would hide part of it (`ConfigRedactor.redactLine`: secret
    /// names and flags, password options of database tools, URL credentials, token shapes,
    /// long random runs). Fails towards withholding: a long hash reads as a secret too.
    static func touchesSecrets(_ raw: String) -> Bool {
        [raw, SupervisorText.line(raw, maxBytes: ConfigRedactor.maxLineBytes)].contains { text in
            let cut = SupervisorText.bounded(text, maxBytes: ConfigRedactor.maxLineBytes)
            return SupervisorContext.isSecretRelated(text: text) || ConfigRedactor.redactLine(cut) != cut
        }
    }

    // MARK: - Text

    private static func line(_ text: String) -> String {
        SupervisorText.line(text, maxBytes: maxNameBytes)
    }

    private static func summaryLine(_ text: String) -> String {
        SupervisorText.line(text, maxBytes: maxSummaryBytes)
    }

    /// `text` as one clean line in double quotes, with `\` and `"` escaped, so a separator
    /// inside it (` · `, `, `, `; `) cannot pass for the host's own.
    static func quoted(_ text: String, maxBytes: Int = maxNameBytes) -> String {
        let escaped = SupervisorText.line(text, maxBytes: maxBytes)
            .replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"" + escaped + "\""
    }
}

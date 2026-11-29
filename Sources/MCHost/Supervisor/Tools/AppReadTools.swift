import Foundation
import MCProtocol

/// Read tools over the app itself: what the user sees in the sidebar, the Sessions area,
/// the inbox, the dashboard and the Artifacts panel. Chat runs only, but for the project and
/// session lists, which the doctor reads too. Everything returned was written by sessions,
/// repositories or commands: the agent fences it as untrusted.
enum AppReadTools {
    static let listProjects = "list_projects"
    static let listSessions = "list_sessions"
    static let listDecisions = "list_decisions"
    static let usage = "get_usage"
    static let listArtifacts = "list_artifacts"
    static let sessionTimeline = "read_session_timeline"
    static let maxListed = 60
    static let maxDetailBytes = 300
    static let maxTimelineBytes = 16 << 10
    static let unknownSession = ToolRefusal("refused: no session of this app has that id")

    static let group = SupervisorToolGroup(
        name: "app", tools: all,
        guidance: "The app's tools show what the user sees in the sidebar, the Sessions area, the Inbox and the "
            + "dashboard. Take session ids from \(listSessions).")

    static let all: [SupervisorTool] = [
        tool(listProjects, "List the user's projects: name, live sessions and whether it has a logo.", kinds: [.chat, .doctor]) {
            _, context in
            let lines = context.projects.prefix(maxListed).map { project in
                let live = context.sessions.filter { $0.projectPath == project.path }.count
                return line(project.name) + " · \(live) sessions" + (project.logoHash == nil ? "" : " · has a logo")
            }
            return .success(listing(lines))
        },
        tool(
            listSessions, "List the sessions the app runs (in a project's thread: that project's): id, name, project, status, agent and task.",
            ["project": SupervisorTool.string("Only sessions of the project with this name")], kinds: [.chat, .doctor]
        ) { input, context in
            let wanted = input["project"]?.stringValue?.lowercased()
            let lines = context.readableSessions.filter { wanted == nil || projectName($0.projectPath).lowercased() == wanted }
                .prefix(maxListed).map(describe)
            return .success(listing(lines))
        },
        tool(
            listDecisions,
            "List approval requests, each with its id: those waiting for the user, then the latest decided ones. A "
                + "request that touches secrets is listed without its command."
        ) { _, context in
            .success(listing(context.decisions.prefix(maxListed).map { describe($0, sessions: context.sessions) }))
        },
        tool(usage, "The Claude subscription's limits as last reported, and each session's context use and cost estimate.") {
            _, context in
            .success(describe(await context.app.usage(), sessions: context.sessions))
        },
        tool(
            listArtifacts, "List the files a session produced (its artifacts): path, kind and size.",
            ["sessionId": SupervisorTool.string("A session id from list_sessions")], required: ["sessionId"]
        ) { input, context in
            guard let session = session(input, context), let items = await context.app.artifacts(session.id) else {
                return .failure(unknownSession)
            }
            let lines = items.prefix(maxListed).map { item in
                line(item.relativePath) + " · " + item.kind.rawValue + " · \(item.sizeBytes) bytes"
            }
            return .success(listing(lines))
        },
        tool(
            sessionTimeline, "Read the latest messages of a session's conversation (what the user asked, what the agent answered).",
            ["sessionId": SupervisorTool.string("A session id from list_sessions")], required: ["sessionId"]
        ) { input, context in
            guard let session = session(input, context) else { return .failure(unknownSession) }
            let excerpts = await context.app.sessionTimeline(session.id)
            let text = excerpts.isEmpty ? "(no conversation yet)" : excerpts.joined(separator: "\n---\n")
            return .success(SupervisorText.clean(text, maxBytes: maxTimelineBytes))
        },
    ]

    private static func tool(
        _ name: String, _ description: String, _ properties: [String: JSONValue] = [:], required: [String] = [],
        kinds: Set<SupervisorRunKind> = [.chat], _ run: @escaping @Sendable (JSONValue, ToolContext) async -> Result<String, ToolRefusal>
    ) -> SupervisorTool {
        SupervisorTool(
            name: name, description: description, inputSchema: SupervisorTool.schema(properties, required: required),
            kinds: kinds, needsProject: false, handler: .read(run))
    }

    /// The session the input names, when the host runs it and the run may read it
    /// (`ToolContext.readableSessions`).
    static func session(_ input: JSONValue, _ context: ToolContext) -> SessionInfo? {
        let id = input["sessionId"]?.stringValue
        return context.readableSessions.first { $0.id == id }
    }

    private static func line(_ text: String) -> String {
        SupervisorText.line(text, maxBytes: 200)
    }

    private static func listing(_ lines: [String]) -> String {
        lines.isEmpty ? "(none)" : lines.joined(separator: "\n")
    }

    static func projectName(_ path: String) -> String {
        URL(fileURLWithPath: path).lastPathComponent
    }

    static func describe(_ session: SessionInfo) -> String {
        [
            line(session.id), line(session.displayName), line(projectName(session.projectPath)), session.status.rawValue,
            session.agent.rawValue, line(session.task ?? "no task"),
        ].joined(separator: " · ")
    }

    /// One decision, led by its id (for `read_decision`); never the command of one that touches
    /// secrets, in its detail or its headline.
    static func describe(_ record: DecisionRecord, sessions: [SessionInfo]) -> String {
        let session = sessions.first { $0.id == record.sessionId }.map(\.displayName) ?? record.sessionId
        let detail = SupervisorContext.isSecretRelated(record)
            ? "(command withheld: it touches secrets)"
            : SupervisorText.line(record.detail, maxBytes: maxDetailBytes)
        let headline = SupervisorContext.shownHeadline(record, sessions: sessions)
        return [record.id.uuidString, record.status.rawValue, line(record.toolName), line(headline), line(session), detail]
            .joined(separator: " · ")
    }

    static func describe(_ usage: SubscriptionUsage?, sessions: [SessionInfo]) -> String {
        var lines: [String] = []
        if let usage {
            lines.append("5-hour limit: " + percent(usage.fiveHourPercent))
            lines.append("7-day limit: " + percent(usage.sevenDayPercent))
        } else {
            lines.append("subscription limits: not reported yet")
        }
        lines += sessions.prefix(maxListed).map { session in
            line(session.displayName) + " · context " + percent(session.contextUsedPercent) + " · cost "
                + (session.costUSD.map { String(format: "$%.2f", $0) } ?? "unknown")
        }
        return lines.joined(separator: "\n")
    }

    private static func percent(_ value: Double?) -> String {
        value.map { String(format: "%.0f%%", $0) } ?? "unknown"
    }
}

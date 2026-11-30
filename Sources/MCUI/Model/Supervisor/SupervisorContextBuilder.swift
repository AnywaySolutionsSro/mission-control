import Foundation
import MCProtocol

/// Builds what the supervisor panel attaches about what is on screen. Every piece is
/// sanitized and bounded here, and the whole again by `SupervisorContext` (≤ 16 KiB). The
/// command of a decision flagged as touching secrets (`SupervisorContext.isSecretRelated`)
/// is never included: such a decision is told by its tool, headline and rule only.
enum SupervisorContextBuilder {
    enum Limits {
        static let turns = 20
        static let turnBytes = 600
        static let toolsPerTurn = 8
        static let detailBytes = 4_096
        static let summaryBytes = 6_144
        static let planSteps = 20
        static let ideas = 20
        static let decided = 20
        static let sessions = 20
        static let headlines = 10
        static let goals = 20
        static let notes = 40
        static let line = 200
    }

    static let withheld = "The command is withheld: it touches secrets."

    // MARK: Decisions

    static func decision(_ record: DecisionRecord, session: SessionInfo?) -> SupervisorContext {
        let headline = SupervisorContext.shownHeadline(record, sessions: session.map { [$0] } ?? [])
        var lines = [
            "Approval request (\(record.status.rawValue))",
            "Tool: " + line(record.toolName),
            "Headline: " + line(headline),
            "Rule: " + line(record.ruleReason ?? "none"),
        ]
        if let session {
            lines.append("Session: " + line(session.title ?? session.task ?? session.name) + " in " + line(CardText.projectName(session.projectPath)))
        }
        if SupervisorContext.isSecretRelated(record) {
            lines.append(withheld)
        } else {
            lines.append("Command:")
            lines.append(TextSanitizer.multiline(record.detail, maxBytes: Limits.detailBytes))
            if record.detailTruncated {
                lines.append("(The host cut this command: it is longer than shown.)")
            }
        }
        return SupervisorContext(
            area: .inbox, projectPath: session?.projectPath, sessionId: record.sessionId, decisionId: record.id,
            item: headline, excerpt: lines.joined(separator: "\n"))
    }

    /// The inbox with no card selected: how many wait, and their headlines. A request that
    /// touches secrets is named by its tool only (`SupervisorContext.shownHeadline`): the
    /// host's headline carries the command.
    static func inbox(pending: [DecisionRecord]) -> SupervisorContext {
        let headlines = pending.prefix(Limits.headlines).map { "- " + line(SupervisorContext.shownHeadline($0, sessions: [])) }
        let lines = ["\(pending.count) approval request(s) waiting."] + headlines
        return SupervisorContext(area: .inbox, item: "\(pending.count) waiting", excerpt: lines.joined(separator: "\n"))
    }

    /// The latest resolved decisions: verdict, who decided, headline (never a command; a
    /// request that touches secrets by its tool only).
    static func decided(_ records: [DecisionRecord]) -> SupervisorContext {
        let shown = records.prefix(Limits.decided)
        let lines = shown.map { record in
            "- \(record.status.rawValue) by \(decider(record.decidedBy)): "
                + line(SupervisorContext.shownHeadline(record, sessions: []))
        }
        let excerpt = (["The latest \(shown.count) decisions, newest first:"] + lines).joined(separator: "\n")
        return SupervisorContext(area: .decided, item: "last \(shown.count)", excerpt: excerpt)
    }

    static func decider(_ by: DecidedBy?) -> String {
        switch by {
        case .rule(let name): "rule " + line(name)
        case .user: "you"
        case .phone: "you, from your phone"
        case nil: "nobody (expired)"
        }
    }

    // MARK: Sessions

    static func session(_ info: SessionInfo, rows: [TimelineRow], plan: [PlanStep]) -> SupervisorContext {
        var lines = [
            "Session: " + line(info.displayName),
            "Project: " + line(CardText.projectName(info.projectPath)),
            "Status: " + info.status.rawValue,
            "Agent: " + info.agent.rawValue,
            "Model: " + line(info.model ?? "unknown"),
            "Task: " + line(info.task ?? "none"),
        ]
        if !plan.isEmpty {
            lines.append("Plan:")
            lines += plan.prefix(Limits.planSteps).map { "- [\($0.state.rawValue)] " + line($0.title) }
        }
        lines.append("Recent conversation, oldest first:")
        lines += rows.suffix(Limits.turns).map(turn)
        return SupervisorContext(
            area: .sessions, projectPath: info.projectPath, sessionId: info.id, item: info.displayName,
            excerpt: lines.joined(separator: "\n"))
    }

    static func turn(_ row: TimelineRow) -> String {
        switch row {
        case .user(_, _, let text): "user: " + TextSanitizer.multiline(text, maxBytes: Limits.turnBytes)
        case .assistant(_, _, let text): "assistant: " + TextSanitizer.multiline(text, maxBytes: Limits.turnBytes)
        case .tools(_, let calls):
            "tools: " + calls.prefix(Limits.toolsPerTurn).map { call in
                line(call.name) + " " + line(call.summary) + " (" + call.status.rawValue + ")"
            }.joined(separator: "; ")
        case .notice(_, _, let text): "notice: " + line(text)
        }
    }

    /// The Sessions area with none open: each session's name, status and project.
    static func sessions(_ list: [SessionInfo]) -> SupervisorContext {
        let lines = list.prefix(Limits.sessions).map { session in
            "- " + line(session.displayName) + " · " + session.status.rawValue + " · " + line(CardText.projectName(session.projectPath))
        }
        let excerpt = (["\(list.count) session(s):"] + lines).joined(separator: "\n")
        return SupervisorContext(area: .sessions, item: "\(list.count) sessions", excerpt: excerpt)
    }

    // MARK: Project and dashboard

    static func project(path: String, name: String, summary: String?, ideas: [String]) -> SupervisorContext {
        var lines = ["Project: " + line(name)]
        if let summary {
            lines += ["Summary:", TextSanitizer.multiline(summary, maxBytes: Limits.summaryBytes)]
        }
        if !ideas.isEmpty {
            lines.append("Ideas on the page:")
            lines += ideas.prefix(Limits.ideas).map { "- " + line($0) }
        }
        return SupervisorContext(area: .project, projectPath: path, item: name, excerpt: lines.joined(separator: "\n"))
    }

    /// The dashboard's numbers: subscription usage and the Studio's health, as label/value.
    static func dashboard(usage: SubscriptionUsage?, health: [(label: String, value: String)]) -> SupervisorContext {
        var lines = [
            "Claude 5-hour limit used: " + percent(usage?.fiveHourPercent),
            "Claude 7-day limit used: " + percent(usage?.sevenDayPercent),
        ]
        lines += health.prefix(Limits.sessions).map { line($0.label) + ": " + line($0.value) }
        return SupervisorContext(area: .dashboard, item: "usage and health", excerpt: lines.joined(separator: "\n"))
    }

    /// Home: the dashboard's numbers, the headlines waiting on the user and each session's
    /// name, status and project. Sent as the dashboard area (hosts know no "home"), item "home".
    static func home(
        usage: SubscriptionUsage?, health: [(label: String, value: String)], pending: [DecisionRecord],
        sessions: [SessionInfo], projectCount: Int
    ) -> SupervisorContext {
        var lines = ["The user is on Home, the app's overview."]
        lines += dashboard(usage: usage, health: health).excerpt.split(separator: "\n").map(String.init)
        lines.append("Projects: \(projectCount)")
        lines += inbox(pending: pending).excerpt.split(separator: "\n").map(String.init)
        lines += self.sessions(sessions).excerpt.split(separator: "\n").map(String.init)
        return SupervisorContext(area: .dashboard, item: "home", excerpt: lines.joined(separator: "\n"))
    }

    /// The Supervisor page: the board's open goals, each with its progress and next step.
    @MainActor
    static func goals(_ plans: [GoalWithSteps]) -> SupervisorContext {
        let open = plans.filter { GoalBoardStore.isOpen($0.goal) }
        var lines = ["The user is on the Supervisor page, looking at the goals board."]
        lines += open.prefix(Limits.goals).map { plan in
            let counts = BoardProgress.counts(plan)
            let next = BoardProgress.next(in: plan.steps).map { " · next: " + line($0.title) } ?? ""
            let project = plan.goal.projectPath.map { " (" + line(CardText.projectName($0)) + ")" } ?? ""
            return "- " + line(plan.goal.title) + project + " · \(counts.done) / \(counts.total)" + next
        }
        return SupervisorContext(
            area: .supervisor, item: AppModel.goalCount(open.count), excerpt: lines.joined(separator: "\n"))
    }

    /// The Memory tab: the notes it lists (as filtered), each with its kind and scope. Already
    /// cleaned (`MemoryNoteModel`), cut again to a line.
    static func memory(_ notes: [MemoryNoteModel]) -> SupervisorContext {
        var lines = ["The user is on the Supervisor page, looking at its memory (the notes it is shown)."]
        lines += notes.prefix(Limits.notes).map { note in
            "- " + MemoryStore.kindLabel(note.kind) + " (" + line(note.scopeLabel) + "): " + line(note.text)
        }
        return SupervisorContext(area: .supervisor, item: "Memory · " + AppModel.noteCount(notes.count), excerpt: lines.joined(separator: "\n"))
    }

    static func percent(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "unknown" }
        return "\(Int(min(max(value, 0), 100).rounded())) %"
    }

    static func line(_ text: String) -> String {
        TextSanitizer.plain(text, maxLength: Limits.line)
    }
}

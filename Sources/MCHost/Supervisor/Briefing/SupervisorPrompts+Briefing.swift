import Foundation
import MCProtocol

/// The briefing's prompts (assistant spec §8.5). The host's own words are outside the fence;
/// goal titles, project names and commit subjects were written by the user, repositories or
/// agents and go inside it.
extension SupervisorPrompts {
    /// Characters the briefing is asked to stay within: one feed row's detail
    /// (`SuggestionStore.maxDetailBytes`, 1000 bytes) with room for a few wide characters.
    static let briefingCharacters = 800
    /// Followed goals a briefing's prompt lists at most.
    static let maxBriefingGoals = 30

    /// The briefing's system prompt: it reads and never proposes, whatever it is offered.
    static func briefingSystem(_ due: BriefingSchedule.Due, fence: UntrustedFence, tools: [String], guidance: [String]) -> String {
        let parts = [
            "You are the Supervisor in Octopod, writing the user's \(due.rawValue) briefing. You read; you never act or "
                + "propose, and nothing you write is carried out. " + toolLine(tools),
            untrusted(fence),
        ] + guidance + [task(.briefing)]
        return parts.joined(separator: "\n\n")
    }

    /// The briefing's user prompt: the day, where its news starts, the goals the user follows
    /// and, per project of those goals, the commits since then (`commits`, already read and
    /// bounded by the host).
    static func briefing(
        _ due: BriefingSchedule.Due, now: Date, since: Date, goals: [Goal], projects: [ProjectInfo],
        commits: [(project: ProjectInfo, lines: [String])], fence: UntrustedFence
    ) -> String {
        let iso = ISO8601DateFormatter()
        var names: [String: String] = [:]
        for project in projects where names[project.path] == nil { names[project.path] = project.name }
        let listed = goals.prefix(maxBriefingGoals).map { goal in
            let project = goal.projectPath.map { names[$0] ?? "an unlisted project" } ?? "no project"
            return "- " + SupervisorText.line(goal.title, maxBytes: BoardLimits.titleBytes) + " · "
                + SupervisorText.line(project, maxBytes: 200)
        }
        let log = commits.map { entry in
            (["project: " + SupervisorText.line(entry.project.name, maxBytes: 200)]
                + (entry.lines.isEmpty ? ["(no commits)"] : entry.lines)).joined(separator: "\n")
        }
        let head = (due == .weekly ? "Write the weekly briefing" : "Write the daily briefing")
            + " for \(iso.string(from: now)). Its news starts at \(iso.string(from: since)). Read what needs the user "
            + "(attention), the board (read_board) and the sessions (list_sessions) before you write."
        return [
            head,
            fence.wrap("goals the user follows (title · project)", listed.isEmpty ? "(none)" : listed.joined(separator: "\n")),
            fence.wrap("commits since the briefing's news starts, by project", log.isEmpty ? "(none)" : log.joined(separator: "\n\n")),
        ].joined(separator: "\n\n")
    }
}

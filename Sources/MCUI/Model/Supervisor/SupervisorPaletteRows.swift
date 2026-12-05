import Foundation
import MCProtocol

/// The command palette's "Supervisor" section (spec §8.2) and its "Ask the Supervisor" row.
/// The section's rows are fixed strings, built once for the process; a keystroke only ranks
/// them. Typed text is never run: the ask row sends it to the Supervisor as a message.
public enum SupervisorPaletteRows {
    public static let section = "Supervisor"
    /// What the ask row's title starts with.
    public static let askPrefix = "Ask the Supervisor: "
    /// The longest part of the typed text the ask row shows, in Characters (the whole text is sent).
    static let askShownLength = 60

    /// What a row of the section does.
    public enum Row: String, CaseIterable, Sendable {
        case whatNeedsMe, nextStep, goals, newGoal, memory, briefing, doctor
        /// Revokes every standing grant at once, as ⌃⌘. does; listed only while a grant is live.
        case revokeGrants

        var title: String {
            switch self {
            case .whatNeedsMe: "What needs me?"
            case .nextStep: "Start the next step"
            case .goals: "Goals"
            case .newGoal: "New goal…"
            case .memory: "Memory"
            case .briefing: "Today's briefing"
            case .doctor: "Doctor"
            case .revokeGrants: "Revoke all grants"
            }
        }

        var summary: String {
            switch self {
            case .whatNeedsMe: "Ask the Supervisor what to look at first"
            case .nextStep: "Open the next step's brief, or ask for one"
            case .goals: "The Supervisor page's goals board"
            case .newGoal: "Add a goal to the board"
            case .memory: "What the Supervisor remembers, to check and edit"
            case .briefing: "Show the briefing in the feed"
            case .doctor: "Ask about your agents' setup"
            case .revokeGrants: "End every grant you gave the Supervisor, now"
            }
        }

        /// Needs a host that serves the assistant (the board, the notes' edits).
        var needsAssistant: Bool {
            switch self {
            case .nextStep, .goals, .newGoal, .memory: true
            case .whatNeedsMe, .briefing, .doctor, .revokeGrants: false
            }
        }
    }

    /// The question "What needs me?" sends, as if typed.
    static let whatNeedsMePrompt = "What needs me first, and why?"

    /// Every row of the section but "Revoke all grants", built once.
    static let all: [PaletteRow] = Row.allCases.filter { $0 != .revokeGrants }.map(row)
    /// "Revoke all grants", listed only while the host says a grant is live.
    static let revokeGrantsRow = row(.revokeGrants)
    /// The rows a host without the assistant can serve.
    static let basic: [PaletteRow] = all.filter { row in
        guard case .supervisor(let kind) = row.action, !kind.needsAssistant else { return false }
        return true
    }

    /// The section as this host can serve it; "Revoke all grants" only while a grant is live.
    static func rows(hostServesAssistant: Bool, grantsLive: Bool = false) -> [PaletteRow] {
        (hostServesAssistant ? all : basic) + (grantsLive ? [revokeGrantsRow] : [])
    }

    static func row(_ row: Row) -> PaletteRow {
        PaletteRow(
            id: "supervisor:" + row.rawValue, title: row.title, summary: row.summary, section: section,
            action: .supervisor(row), caution: nil)
    }

    /// What the next-step row's title starts with.
    public static let nextStepPrefix = "Start the next step: "

    /// "Start the next step: <title>", the step's title cleaned and cut.
    static func nextStepRow(_ step: GoalStep) -> PaletteRow {
        PaletteRow(
            id: "supervisor:next-step", title: nextStepPrefix + SupervisorText.line(step.title, maxLength: askShownLength),
            summary: "Open its brief, or ask for one", section: section, action: .startStep(step.id), caution: nil)
    }

    /// The row offered when the typed text matches no other: it sends the text, trimmed, to the
    /// Supervisor. Its title shows the text cleaned and cut; nil for blank text.
    static func askRow(for query: String) -> PaletteRow? {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return PaletteRow(
            id: "supervisor:ask", title: askPrefix + CardText.plain(text, maxLength: askShownLength),
            summary: "With what you're looking at", section: section, action: .askSupervisor(text), caution: nil)
    }
}

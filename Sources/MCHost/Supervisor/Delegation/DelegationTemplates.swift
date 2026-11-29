import Foundation
import MCProtocol

/// The first line a workflow gives a proposed session's prompt: the user's own skill for it
/// when the agent's last known catalog lists that skill, otherwise a plain sentence. Host
/// code and a fixed table: the model picks a workflow, never the command, so it cannot name
/// a command the catalog does not list.
enum DelegationTemplates {
    /// How a session's prompt opens.
    enum Opening: Equatable, Sendable {
        /// A command of the agent's catalog, with its leading slash ("/superpowers:writing-plans").
        case command(String)
        case sentence(String)
        /// Nothing before the prompt (`free`).
        case nothing
    }

    /// The command the workflow prefers per agent, without its slash, used only if the
    /// catalog lists it. Codex is given none: its catalog names skills differently.
    static let preferred: [DelegationWorkflow: [AgentKind: String]] = [
        .brainstorm: [.claude: "superpowers:brainstorming"],
        .plan: [.claude: "superpowers:writing-plans"],
        .implement: [.claude: "superpowers:test-driven-development"],
        .debug: [.claude: "superpowers:systematic-debugging"],
    ]

    /// The sentence a workflow opens with when its command is not listed; nil for `free`.
    static func sentence(_ workflow: DelegationWorkflow) -> String? {
        switch workflow {
        case .brainstorm: "Explore the idea and its options before deciding anything; change no files."
        case .plan: "Write a plan before any code."
        case .implement: "Implement this test-first: a failing test, then the code that makes it pass."
        case .review: "Review the changes and report what you find, most severe first; change no files."
        case .debug: "Find the root cause before changing anything, and prove the fix with a test."
        case .research: "Research this and leave a written report; do not change the project's code."
        case .free: nil
        }
    }

    /// The workflow's command when `catalog` (the agent's command names, without slashes)
    /// lists it exactly, otherwise its sentence, or nothing for `free`.
    static func opening(_ workflow: DelegationWorkflow, agent: AgentKind, catalog: [String]) -> Opening {
        if let command = preferred[workflow]?[agent], catalog.contains(command) { return .command("/" + command) }
        return sentence(workflow).map(Opening.sentence) ?? .nothing
    }

    /// The prompt the session is started with: the opening, then the brief's prompt. A
    /// command takes the prompt as its arguments, on the same line.
    static func prompt(for brief: SessionBrief, opening: Opening) -> String {
        switch opening {
        case .command(let command): command + " " + brief.prompt
        case .sentence(let sentence): sentence + "\n\n" + brief.prompt
        case .nothing: brief.prompt
        }
    }
}

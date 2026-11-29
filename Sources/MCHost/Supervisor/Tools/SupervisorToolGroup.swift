import Foundation
import MCProtocol

/// One family of the supervisor's tools, in its own file: the tools, and the sentence or two
/// the system prompt adds when one of them is offered to a run. A run that is offered no
/// tool of a group does not pay for its guidance.
struct SupervisorToolGroup: Sendable {
    /// A short name ("git", "review", …).
    let name: String
    let tools: [SupervisorTool]
    /// One or two sentences for the system prompt; empty for none.
    let guidance: String
    /// The tools the guidance is about: it is given only to a run offered one of them.
    /// Empty when it is about every tool of the group.
    var guidanceTools: Set<String> = []
}

/// The assistant's groups, empty until their tasks give them tools. A run offered none of
/// their tools gets none of their guidance.
extension SupervisorToolGroup {
    /// Goals and plans: reading the board and proposing a plan.
    static let plan = SupervisorToolGroup(name: "plan", tools: [], guidance: "")

    /// Session briefs and batches of them.
    static let delegation = SupervisorToolGroup(name: "delegation", tools: [], guidance: "")

    /// Note kinds, the global scope and retiring a note.
    static let memory = SupervisorToolGroup(name: "memory", tools: [], guidance: "")

    /// What a session's checks say, what is ready to ship and what needs the user.
    static let follow = SupervisorToolGroup(name: "follow", tools: [], guidance: "")
}

extension SupervisorTools {
    /// Every group, v1 first, then the second set in the order of the plan's file map, then the
    /// assistant's. The
    /// registry is their concatenation, so the order is also the order tools are offered in.
    static let groups: [SupervisorToolGroup] = [
        ProjectReadTools.group, AppReadTools.group, ProposalTools.group, HousekeepingTools.group,
        GitReadTools.group, ProjectNavTools.group, ReviewReadTools.group, SelfReadTools.group, GitProposalTools.group,
        NoteTools.group, SessionReadTools.group, SessionControlTools.group, DecisionReviewTools.group,
        StudioReadTools.group, SuggestionTools.group, DoctorReadTools.group, DoctorProposalTools.group,
        .plan, .delegation, .memory, .follow,
    ]

    /// Bytes the tool definitions offered to one run may total (`submit_ideas` aside). Every
    /// request sends them again, so a cheap run stays cheap.
    static func definitionBudget(_ kind: SupervisorRunKind) -> Int {
        switch kind {
        case .summary: 4 << 10
        case .ideas: 8 << 10
        case .chat: 20 << 10
        case .doctor: 12 << 10
        case .briefing: 8 << 10
        }
    }

    /// UTF-8 bytes of one tool's description.
    static let maxDescriptionBytes = 400
}

extension SupervisorToolRegistry {
    /// Runs one call within the run's allowance. A read is refused once the run has read all
    /// it may; a call's cost (a git process, a GitHub read) is spent before its handler runs,
    /// even when the handler then refuses, and a call whose cost is spent is refused unrun.
    /// A read tool's text is untrusted and is cut to the bytes left; a mutating tool only
    /// ever yields a proposal.
    func call(_ name: String, input: JSONValue, context: ToolContext, allowance: inout RunAllowance) async -> ToolOutcome {
        guard let tool = tool(named: name), tool.isOffered(in: context) else {
            return .refused("unknown tool or missing arguments")
        }
        if tool.isReadOnly, allowance.bytes <= 0 { return .refused(RunAllowance.noBytes) }
        if let refusal = allowance.spend(tool.cost) { return .refused(refusal) }
        switch tool.handler {
        case .propose(let propose):
            switch await propose(input, context) {
            case .success(let action): return .proposal(action)
            case .failure(let refusal): return .refused(refusal.reason)
            }
        case .read(let read):
            switch await read(input, context) {
            case .success(let text):
                let bounded = SupervisorText.bounded(text, maxBytes: allowance.bytes)
                allowance.bytes -= max(bounded.utf8.count, 1)
                return .text(bounded)
            case .failure(let refusal):
                return .refused(refusal.reason)
            }
        }
    }

    /// The names of the tools offered to this run, and the guidance of each group with one of
    /// them offered, for the system prompt.
    func promptParts(in context: ToolContext) -> (tools: [String], guidance: [String]) {
        let names = offered(in: context).map(\.name)
        let offered = Set(names)
        let guidance = SupervisorTools.groups.filter { group in
            !group.guidance.isEmpty && group.tools.contains { tool in
                offered.contains(tool.name) && (group.guidanceTools.isEmpty || group.guidanceTools.contains(tool.name))
            }
        }.map(\.guidance)
        return (names, guidance)
    }
}

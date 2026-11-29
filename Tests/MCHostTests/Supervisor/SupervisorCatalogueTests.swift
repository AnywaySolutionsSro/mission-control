import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The catalogue as built, against the specs that name it: tools v2 §5 (v1 and S0–S12), §15
/// (the doctor), §17.5 (suggestions), and the assistant spec's plan, memory and follow tools.
@Suite struct SupervisorCatalogueTests {
    /// Tools v2 §5: v1's tools and those S0–S12 build.
    static let toolsV2 = [
        "read_file", "list_dir", "search", "git_status", "find_project_logos", "list_projects", "list_sessions", "list_decisions", "get_usage",
        "list_artifacts", "read_session_timeline", "disk_overview", "disk_usage", "ai_leftovers", "propose_session", "propose_session_reply",
        "propose_project_logo", "propose_cleanup", "project_tree", "find_files", "search_projects", "read_project_file", "git_log", "git_show",
        "git_diff", "git_branches", "git_worktrees", "pull_request", "session_changes", "session_diff", "read_artifact", "read_decision",
        "list_ideas", "read_summary", "supervisor_budget", "propose_git_action", "propose_note", "session_state", "session_activity",
        "agent_status", "propose_session_control", "propose_decision_review", "studio_health", "session_ports",
    ]
    /// Tools v2 §15.2–§15.4: the doctor's reads and its two proposals.
    static let doctor = [
        "agent_setup", "agent_config", "list_hooks", "read_hook_script", "mcp_config", "check_agent_config", "propose_hook_test",
        "propose_config_change",
    ]
    /// Tools v2 §17.5: the suggestions feed for the chat.
    static let suggestions = ["list_suggestions"]
    /// The assistant spec: reading the board and following work. Held back until their cards
    /// are drawn (A6): `propose_sessions` (`DelegationTools.isOffered`), `propose_plan`
    /// (`PlanTools.proposesPlans`) and `propose_note_retire` (`MemoryTools.retiresNotes`).
    static let assistant = ["read_board", "session_checks", "ship_readiness", "attention"]

    @Test func theBuiltCatalogueIsExactlyTheSpecs() {
        let names = SupervisorTools.registry.tools.map(\.name)
        #expect(names.count == Set(names).count)
        #expect(Set(names) == Set(Self.toolsV2 + Self.doctor + Self.suggestions + Self.assistant))
        #expect(!DelegationTools.isOffered && !PlanTools.proposesPlans && !MemoryTools.retiresNotes)
        for held in [DelegationTools.proposeSessions, PlanTools.proposePlan, MemoryTools.proposeRetire] {
            #expect(!names.contains(held))
        }
    }

    @Test func everyProposingToolReturnsOnlyAThreadAction() async {
        let proposing = SupervisorTools.registry.tools.filter { !$0.isReadOnly }
        // A tool proposes exactly when its name says so.
        #expect(proposing.map(\.name).allSatisfy { $0.hasPrefix("propose_") })
        #expect(SupervisorTools.registry.tools.filter(\.isReadOnly).allSatisfy { !$0.name.hasPrefix("propose_") })
        #expect(proposing.count == 10)
        for tool in proposing {
            if case .object(let definition) = tool.mcpDefinition, case .object(let hints)? = definition["annotations"] {
                #expect(hints["readOnlyHint"] == .bool(false))
            } else {
                Issue.record("\(tool.name) has no MCP annotations")
            }
            for kind in tool.kinds {
                var allowance = RunAllowance(kind: kind)
                let outcome = await SupervisorTools.registry.call(tool.name, input: .object([:]), context: fullContext(kind), allowance: &allowance)
                // No text ever comes back from a proposing tool: a proposal or a refusal.
                switch outcome {
                case .text(let text): Issue.record("\(tool.name) returned text: \(text)")
                case .proposal, .refused: break
                }
            }
        }
    }

    @Test func noGroupIsLeftEmpty() {
        // One group is empty on purpose: `delegation`, switched off until its cards are drawn.
        // It adds no guidance.
        let empty = SupervisorTools.groups.filter(\.tools.isEmpty)
        #expect(empty.map(\.name) == ["delegation"])
        #expect(empty.allSatisfy { $0.guidance.isEmpty })
        let filled = SupervisorTools.groups.filter { !$0.tools.isEmpty }
        #expect(filled.count == SupervisorTools.groups.count - 1)
        #expect(!DelegationTools.group(enabled: true).tools.isEmpty)
        #expect(MemoryTools.group.tools.map(\.name).contains(MemoryTools.proposeNote))
    }
}

import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// `DelegationTemplates`: the first lines a workflow gives a session's prompt.
@Suite struct DelegationTemplatesTests {
    @Test func theSkillCommandIsUsedOnlyWhenTheCatalogListsIt() {
        #expect(DelegationTemplates.opening(.plan, agent: .claude, catalog: ["superpowers:writing-plans"]) == .command("/superpowers:writing-plans"))
        #expect(DelegationTemplates.opening(.plan, agent: .claude, catalog: []) == .sentence("Write a plan before any code."))
        // A near miss is not the command.
        for listed in ["/superpowers:writing-plans", "superpowers:writing-plans ", "Superpowers:writing-plans", "writing-plans"] {
            #expect(DelegationTemplates.opening(.plan, agent: .claude, catalog: [listed]) == .sentence("Write a plan before any code."))
        }
    }

    @Test func eachWorkflowNamesItsSkillWhenListed() {
        let expected: [DelegationWorkflow: String] = [
            .brainstorm: "superpowers:brainstorming", .plan: "superpowers:writing-plans",
            .implement: "superpowers:test-driven-development", .debug: "superpowers:systematic-debugging",
        ]
        #expect(DelegationTemplates.preferred.mapValues { $0[.claude] } == expected)
        for (workflow, command) in expected {
            #expect(DelegationTemplates.opening(workflow, agent: .claude, catalog: [command]) == .command("/" + command))
        }
    }

    @Test func onlyClaudeIsGivenACommandAndNoneStartsWithASlash() {
        let commands = DelegationTemplates.preferred.values.flatMap(\.values)
        #expect(DelegationTemplates.preferred.values.allSatisfy { Set($0.keys) == [.claude] })
        #expect(commands.allSatisfy { !$0.hasPrefix("/") && !$0.isEmpty })
        let everything = commands
        for agent in [AgentKind.codex, .unknown] {
            #expect(DelegationTemplates.opening(.plan, agent: agent, catalog: everything) == .sentence("Write a plan before any code."))
        }
    }

    @Test func everyWorkflowButFreeHasASentence() {
        for workflow in DelegationWorkflow.allCases {
            let opening = DelegationTemplates.opening(workflow, agent: .claude, catalog: [])
            if workflow == .free {
                #expect(opening == .nothing)
            } else if case .sentence(let sentence) = opening {
                #expect(!sentence.isEmpty && !sentence.hasPrefix("/") && sentence.utf8.count <= 200)
            } else {
                Issue.record("\(workflow) has no sentence")
            }
        }
        #expect(DelegationTemplates.opening(.free, agent: .claude, catalog: DelegationTemplates.preferred.values.flatMap(\.values)) == .nothing)
    }

    @Test func thePromptStartsWithTheOpening() throws {
        let brief = try #require(SessionBrief(
            title: "Plan", prompt: "Make login faster.", workflow: .plan, agent: .claude, model: nil, effort: nil, mode: .plan,
            isolation: .sameCheckout, stepId: nil))
        #expect(DelegationTemplates.prompt(for: brief, opening: .command("/superpowers:writing-plans"))
            == "/superpowers:writing-plans Make login faster.")
        #expect(DelegationTemplates.prompt(for: brief, opening: .sentence("Write a plan before any code."))
            == "Write a plan before any code.\n\nMake login faster.")
        #expect(DelegationTemplates.prompt(for: brief, opening: .nothing) == "Make login faster.")
    }
}

import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A run of `kind` that may do everything: a project, proposals in a thread and in the panel.
func fullContext(_ kind: SupervisorRunKind) -> ToolContext {
    ToolContext(
        kind: kind, files: ProjectFiles(root: URL(fileURLWithPath: NSTemporaryDirectory())), allowsProposals: true,
        allowsPanelProposals: true)
}

/// Bytes of the definitions as a request sends them.
func encodedBytes(_ values: [JSONValue]) -> Int {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return (try? encoder.encode(JSONValue.array(values)).count) ?? Int.max
}

/// The tool groups: one file per family, wired once into the registry and the prompts.
@Suite struct SupervisorToolGroupTests {
    @Test func theGroupsAreTheV1OnesThenTheNewOnesInOrder() {
        #expect(SupervisorTools.groups.map(\.name) == [
            "project", "app", "proposals", "housekeeping", "git", "projects", "review", "self", "gitProposal",
            "sessions", "sessionControl", "decisionReview", "studio", "suggestions", "doctor", "doctorProposal",
            "plan", "delegation", "memory", "follow",
        ])
        #expect(SupervisorTools.registry.tools.map(\.name) == SupervisorTools.groups.flatMap(\.tools).map(\.name))
        // The v1 groups hold the v1 tools; of the new groups only those built yet hold tools.
        let filled = SupervisorTools.groups.filter { !$0.tools.isEmpty }
        #expect(filled.map(\.name) == [
            "project", "app", "proposals", "housekeeping", "git", "projects", "review", "self", "gitProposal", "sessions", "sessionControl", "decisionReview",
            "studio", "suggestions", "doctor", "doctorProposal",
            "plan", "delegation", "memory", "follow",
        ])
        #expect(filled.allSatisfy { !$0.guidance.isEmpty })
        #expect(SupervisorTools.groups.filter { $0.tools.isEmpty }.allSatisfy { $0.guidance.isEmpty })
        #expect(ProjectReadTools.group.tools.map(\.name) == ProjectReadTools.all.map(\.name))
    }

    @Test func toolNamesAreUniqueAndNoneCanDecideOrAnswer() {
        let names = SupervisorTools.registry.tools.map(\.name)
        #expect(Set(names).count == names.count)
        #expect(names.allSatisfy { !$0.contains("decide") && !$0.contains("answer") })
    }

    @Test func definitionsFitTheirBudgetForEveryKind() throws {
        #expect(SupervisorTools.definitionBudget(.summary) == 4 << 10)
        #expect(SupervisorTools.definitionBudget(.ideas) == 8 << 10)
        #expect(SupervisorTools.definitionBudget(.chat) == 20 << 10)
        #expect(SupervisorTools.definitionBudget(.doctor) == 12 << 10)
        for kind in SupervisorRunKind.allCases {
            let tools = SupervisorTools.registry.offered(in: fullContext(kind))
            // A briefing is offered its four read tools only, whatever its context.
            #expect(kind != .briefing || Set(tools.map(\.name)) == SupervisorTool.briefingTools)
            #expect(!tools.isEmpty)
            #expect(encodedBytes(tools.map(\.apiDefinition)) <= SupervisorTools.definitionBudget(kind))
            #expect(tools.allSatisfy { $0.description.utf8.count <= SupervisorTools.maxDescriptionBytes })
        }
    }

    @Test func everyToolThatStartsAProcessDeclaresItsCost() {
        let costly = SupervisorTools.registry.tools.filter { if case .none = $0.cost { false } else { true } }
        #expect(costly.map(\.name) == [ProjectReadTools.gitStatus] + HousekeepingTools.all.map(\.name) + GitReadTools.all.map(\.name)
            + ReviewReadTools.group.tools.map(\.name) + [GitProposalTools.proposeGitAction] + StudioReadTools.all.map(\.name)
            + [FollowTools.shipReadiness])
        for tool in GitReadTools.all + ReviewReadTools.group.tools.dropLast() + GitProposalTools.all + StudioReadTools.all {
            if case .subprocess = tool.cost {} else { Issue.record("\(tool.name) should cost a git command") }
        }
        // The two tools that run the Git panel's status read reach GitHub.
        for name in [ProjectReadTools.gitStatus, ReviewReadTools.pullRequest] {
            if case .external? = SupervisorTools.registry.tool(named: name)?.cost {} else {
                Issue.record("\(name) should cost a GitHub read")
            }
        }
    }

    @Test func thePromptPartsAreTheOfferedToolsAndTheirGroupsGuidance() {
        let summary = SupervisorTools.registry.promptParts(in: fullContext(.summary))
        #expect(summary.tools == ["read_file", "list_dir", "search", "git_log", "project_tree", "find_files"])
        // A summary has the tree and the file search, not the tools the navigation guidance is about.
        #expect(summary.guidance == [ProjectReadTools.group.guidance, GitReadTools.group.guidance])
        let chat = SupervisorTools.registry.promptParts(in: fullContext(.chat))
        #expect(chat.tools == SupervisorTools.registry.offered(in: fullContext(.chat)).map(\.name))
        #expect(chat.guidance == SupervisorTools.groups.prefix(6).map(\.guidance)
            + [ReviewReadTools.group.guidance, SelfReadTools.group.guidance, GitProposalTools.group.guidance,
               SessionReadTools.group.guidance, SessionControlTools.group.guidance, DecisionReviewTools.group.guidance, StudioReadTools.group.guidance, SuggestionTools.group.guidance,
               PlanTools.group.guidance, DelegationTools.guidance, MemoryTools.group.guidance, FollowTools.group.guidance])
        let none = SupervisorTools.registry.promptParts(in: ToolContext(kind: .summary))
        #expect(none.tools.isEmpty && none.guidance.isEmpty)
    }

    @Test func aProjectIsFoundOnlyByItsExactListedName() throws {
        let project = try TempProject(name: "Atelier")
        defer { project.cleanup() }
        let listed = [project.info, ProjectInfo(name: "twin", path: "/p/a"), ProjectInfo(name: "Twin", path: "/p/b")]
        guard case .found(let info, let files) = ProjectLookup.match("atelier", in: listed) else {
            Issue.record("not found")
            return
        }
        #expect(info == project.info)
        #expect(files.root == ProjectFiles(root: project.root)?.root)
        for name in ["../etc", project.root.path, "atel", ""] {
            guard case .unknown = ProjectLookup.match(name, in: listed) else {
                Issue.record("\(name) should be unknown")
                continue
            }
        }
        guard case .ambiguous = ProjectLookup.match("TWIN", in: listed) else {
            Issue.record("should be ambiguous")
            return
        }
        // A listed project whose folder is gone cannot be opened.
        guard case .unknown = ProjectLookup.match("gone", in: [ProjectInfo(name: "gone", path: "/nonexistent/gone")]) else {
            Issue.record("a missing folder should be unknown")
            return
        }
        #expect(ProjectLookup.unknownReason == "refused: no listed project has that name")
        #expect(ProjectLookup.ambiguousReason == "refused: more than one project has that name")
    }

    @Test func aToolContextStartsWithNothingToReach() async {
        let context = ToolContext()
        #expect(context.git == nil)
        #expect(context.home.isEmpty)
        guard case .unknown = context.project("anything") else {
            Issue.record("should be unknown")
            return
        }
        #expect(await context.reads.ideas("/p").isEmpty)
        #expect(await context.reads.summary("/p") == nil)
        #expect(await context.reads.budget() == nil)
    }
}

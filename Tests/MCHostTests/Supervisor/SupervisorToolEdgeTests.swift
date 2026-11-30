import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// What the Supervisor's tools do at their edges: inputs that are absent or of the wrong
/// kind, a name two projects share, a goal of no project, and v1's `propose_session`.
@Suite(.timeLimit(.minutes(1))) struct SupervisorToolEdgeTests {
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Delegation

    @Test func aWholeNumberIsAbsentAFiniteNumberBelowAMillionOrRefused() {
        #expect(DelegationTools.whole(nil, or: 3) == 3)
        #expect(DelegationTools.whole(.number(2), or: 3) == 2)
        for value: JSONValue in [.string("2"), .number(1e7), .number(-1e7), .number(.infinity), .number(.nan), .number(2.5)] {
            #expect(DelegationTools.whole(value, or: 3) == nil, "\(value)")
        }
    }

    @Test func aBriefWithoutAPromptHasAnEmptyOneAndOnlyAnObjectIsABrief() {
        let brief = DelegationTools.brief(.object(["title": .string("Tidy")]))
        #expect(brief?.title == "Tidy" && brief?.prompt == "" && brief?.workflow == DelegationWorkflow.free.rawValue)
        #expect(DelegationTools.brief(.string("Tidy")) == nil)
    }

    @Test func v1sProposeSessionStillValidatesItsInput() async throws {
        let tool = try #require(ProposalTools.tools(delegation: false).first { $0.name == SessionProposal.tool })
        guard case .propose(let run) = tool.handler else {
            Issue.record("propose_session proposes")
            return
        }
        var context = ToolContext(kind: .chat)
        context.projectPath = "/p/demo"
        #expect(await run(.object(["prompt": .string("Look at the logs")]), context)
            == .success(.startSession(ideaId: nil, prompt: "Look at the logs")))
        #expect(await run(.object([:]), context) == .failure(ToolRefusal("refused: give an ideaId or a prompt")))
    }

    // MARK: Plans

    @Test func aProjectNameTwoProjectsShareIsRefused() {
        var context = ToolContext(kind: .chat)
        context.project = { _ in .ambiguous }
        #expect(PlanTools.project(.string("demo"), context) == .failure(ToolRefusal(ProjectLookup.ambiguousReason)))
    }

    @Test func aGoalOfNoProjectWithNoNextStepAndADerivedStepReadsSo() {
        let goalId = UUID()
        let goal = Goal(id: goalId, title: "Tidy up", projectPath: nil, status: .active, follows: false, createdAt: Self.at)
        let empty = PlanTools.lines(GoalWithSteps(goal: goal, steps: []), [])
        #expect(empty.first?.contains("project (none)") == true && empty.first?.hasSuffix("next: none") == true)
        let step = GoalStep(
            id: UUID(), goalId: goalId, order: 0, title: "Probe", note: nil, workflow: .research, dependsOn: [], manual: .todo,
            sessionId: "s-1", derived: .running)
        let lines = PlanTools.lines(GoalWithSteps(goal: goal, steps: [step]), [])
        #expect(lines.contains { $0.contains(" · running · session s-1 · title: Probe") })
    }

    @Test func aDependencyThatIsNotANumberIsMalformed() {
        let raw: JSONValue = .object([
            "workflow": .string("plan"), "title": .string("Probe"), "dependsOn": .array([.string("first")]),
        ])
        #expect(PlanTools.step(raw) == .failure(PlanTools.malformed))
    }

    // MARK: Doctor, follow and memory

    @Test func codexsTrustOfAProjectIsReadFromItsConfig() throws {
        try DoctorHome.with { home in
            #expect(DoctorProposalTools.isTrusted(.codex, roots: home.roots))
            #expect(!DoctorProposalTools.isTrusted(.codex, roots: AgentConfigRoots(home: home.home.path, project: home.base.path)))
        }
    }

    @Test func oneEndedSignInIsCountedAsOneSession() async throws {
        try await DoctorHome.with { home in
            let context = DoctorLiveStateTests.context(home, [DoctorLiveStateTests.state(DoctorLiveStateTests.session("s1"), needsLogin: true)])
            let lines = await DoctorReadTools.liveLines(context)
            #expect(lines.last == "sign-in ended: claude must be signed in again (1 session)")
        }
    }

    @Test func aBackquotedSpanOfSpacesNamesNoRunner() {
        let note = SupervisorNote(id: UUID(), projectPath: "/p", text: "To check: `   ` then `swift test`", createdAt: Self.at)
        #expect(FollowTools.noteRunners([note]) == [["swift", "test"]])
    }

    @Test func theGlobalThreadReadsTheGlobalNotesOnly() async {
        let note = SupervisorNote(id: UUID(), projectPath: "", text: "Ship on Fridays", createdAt: Self.at)
        let asked = SupervisorLogs.Box<[String?]>([])
        let part = await MemoryPrompt.part(
            thread: "", notes: { path in
                asked.withLock { $0.append(path) }
                return path == nil ? [note] : []
            }, now: Self.at, fence: UntrustedFence())
        #expect(asked.withLock { $0 } == [nil])
        #expect(part?.contains("Ship on Fridays") == true && part?.contains("This project's notes:") == false)
    }
}

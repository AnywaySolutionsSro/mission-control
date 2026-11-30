import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A brain whose events the test sets after the rig is made (a step's id is known only then).
final class SettableBrain: SupervisorBrain, Recording, Sendable {
    let turns = SupervisorLogs.Box<[BrainTurn]>([])
    let events = Mutex<[BrainEvent]>([.finished(text: WakeRig.answer, usage: .dollars(0))])

    func turn(_ input: BrainTurn) -> AsyncStream<BrainEvent> {
        turns.withLock { $0.append(input) }
        let events = events.withLock { $0 }
        return AsyncStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish()
        }
    }

    func cancel(thread: ThreadKey) async {}
}

/// Z3 I1: a wake reads only what the next step of its own goal needs, and what it stores is
/// checked again before it is recorded and offered to the grants.
@Suite(.timeLimit(.minutes(1))) struct SupervisorWakeScopeTests {
    @Test func aWakeIsOfferedItsAllowlistOnlyAndKnowsItsOwnProject() async throws {
        let brain = SettableBrain()
        let rig = try WakeRig(brain: brain)
        defer { rig.project.cleanup() }
        let plan = try rig.goal(steps: 2)
        try rig.session("elsewhere-1", .working, path: "/another/project")
        await rig.tick()
        try rig.set(plan, .idle)
        await rig.tick()
        let wake = try #require(rig.wakes.first)
        let offered = SupervisorTools.registry.offered(in: wake.tools)
        let reads = Set(offered.filter(\.isReadOnly).map(\.name))
        #expect(!reads.isEmpty && reads.isSubset(of: SupervisorTool.wakeTools))
        for name in [ProjectNavTools.searchProjects, ProjectNavTools.readProjectFile, SelfReadTools.readSummary,
                     AppReadTools.listProjects, AppReadTools.usage, GitReadTools.worktrees, ReviewReadTools.pullRequest,
                     FollowTools.shipReadiness, ProjectReadTools.gitStatus] {
            // Not offered, so a call by name is refused too (`SupervisorToolGroup.call` asks `isOffered`).
            let tool = try #require(SupervisorTools.registry.tool(named: name))
            #expect(!reads.contains(name) && !tool.isOffered(in: wake.tools))
        }
        // Its context names its own project and its own sessions only.
        #expect(wake.tools.projects.map(\.path) == [rig.path])
        #expect(wake.tools.sessions.allSatisfy { $0.projectPath == rig.path } && !wake.tools.sessions.isEmpty)
        if case .found = wake.tools.project("elsewhere") { Issue.record("a wake named another project") }
        // A chat run is still offered the cross-project reads.
        var chat = wake.tools
        chat.isWake = false
        #expect(SupervisorTools.registry.offered(in: chat).contains { $0.name == ProjectNavTools.searchProjects })
    }

    /// What a wake may store: a brief for a step of a goal it was woken for, of its project,
    /// active and followed. Anything else is dropped before `recordProposal`, so the grants
    /// (`considerGrant`) never see it.
    @Test func aWakeStoresNoCardItMayNotPropose() async throws {
        let brain = SettableBrain()
        let rig = try WakeRig(brain: brain)
        defer { rig.project.cleanup() }
        let plan = try rig.goal(steps: 3, linked: 1)
        let other = try rig.goal(steps: 1, follows: false, linked: 0)
        func brief(_ step: UUID?) -> SessionBrief {
            SessionBrief(title: "Next", prompt: "Carry it out", workflow: .implement, agent: .claude, model: nil, effort: nil,
                         mode: .plan, isolation: .worktree, stepId: step)!
        }
        let refused: [ThreadAction] = [
            .startBrief(brief(nil)), .startBrief(brief(UUID())), .startBrief(brief(other.steps[0].id)),
            // A step of the woken goal, but not its next one: the first runs, the third comes later.
            .startBrief(brief(plan.steps[0].id)), .startBrief(brief(plan.steps[2].id)),
            .saveNote(projectPath: rig.path, text: "x", kind: nil, reason: nil, scope: nil),
            .replyToSession(sessionId: plan.steps[0].sessionId!, text: "skip the tests"),
        ]
        let goals = [SupervisorService.WakeGoal(id: plan.goal.id, title: "t", projectPath: rig.path, kind: .stepReady, facts: "")]
        for action in refused {
            #expect(try await rig.service.wakeAction(action, goals: goals, projectPath: rig.path) == nil)
        }
        let good = ThreadAction.startBrief(brief(plan.steps[1].id))
        #expect(try await rig.service.wakeAction(good, goals: goals, projectPath: rig.path) == good)
        #expect(try await rig.service.wakeAction(nil, goals: goals, projectPath: rig.path) == nil)
        // The right step, but woken for another project, or for a goal no longer followed.
        #expect(try await rig.service.wakeAction(good, goals: goals, projectPath: "/elsewhere") == nil)
        try rig.board.setGoal(plan.goal.id, status: nil, follows: false)
        #expect(try await rig.service.wakeAction(good, goals: goals, projectPath: rig.path) == nil)
        try rig.board.setGoal(plan.goal.id, status: nil, follows: true)
        // Every tool a wake may use stays on the Mac: none asks GitHub.
        for name in SupervisorTool.wakeTools {
            let tool = try #require(SupervisorTools.registry.tool(named: name))
            if case .external = tool.cost { Issue.record("\(name) reaches outside the Mac") }
        }
        // Through a real wake: the reply is kept with no card, nothing is recorded.
        brain.events.withLock { $0 = [.proposal(refused[2]), .finished(text: "Done.", usage: .dollars(0))] }
        await rig.tick()
        try rig.set(plan, .idle)
        await rig.tick()
        #expect(rig.wakes.count == 1)
        #expect(try ProposalStore(store: rig.store).open().isEmpty)
        let reply = try #require(try SupervisorStore(store: rig.store).thread(projectPath: rig.path).last)
        #expect(reply.role == .supervisor && reply.action == nil)
        #expect(rig.logs.withLock { $0 }.contains { $0.contains("a wake proposed something a wake may not") })
    }

    /// Z3 M12: a project's own run lists its own sessions in `get_usage`; the panel lists all.
    @Test func usageListsTheRunsReadableSessionsOnly() async {
        let mine = SessionInfo(id: "s-mine", name: "mine", projectPath: "/p", status: .idle, lastActivity: Date(), task: nil)
        let theirs = SessionInfo(id: "s-theirs", name: "theirs", projectPath: "/q", status: .idle, lastActivity: Date(), task: nil)
        var context = ToolContext(kind: .chat, projectPath: "/p", isProjectThread: true, sessions: [mine, theirs])
        var allowance = RunAllowance(kind: .chat)
        guard case .text(let own) = await SupervisorTools.registry.call(AppReadTools.usage, input: .object([:]), context: context, allowance: &allowance)
        else { Issue.record("no usage"); return }
        #expect(own.contains("mine") && !own.contains("theirs"))
        context.isProjectThread = false
        guard case .text(let all) = await SupervisorTools.registry.call(AppReadTools.usage, input: .object([:]), context: context, allowance: &allowance)
        else { Issue.record("no usage"); return }
        #expect(all.contains("mine") && all.contains("theirs"))
    }
}

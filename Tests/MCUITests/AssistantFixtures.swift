import Foundation
import MCProtocol
@testable import MCUI

/// The assistant's board, records and cards, for the A6 client tests.
@MainActor
enum AssistantFixtures {
    static let path = ProjectFixtures.path
    static let goalId = Fixtures.id(900)

    static func step(_ n: Int, goal: UUID = goalId, title: String? = nil, workflow: DelegationWorkflow = .implement,
                     dependsOn: [UUID] = [], manual: ManualStatus = .todo, session: String? = nil,
                     derived: DerivedStatus? = nil) -> GoalStep {
        GoalStep(
            id: Fixtures.id(910 + n), goalId: goal, order: n, title: title ?? "Step \(n)", note: nil, workflow: workflow,
            dependsOn: dependsOn, manual: manual, sessionId: session, derived: derived)
    }

    static func goal(_ title: String = "Ship the Supervisor brain", id: UUID = goalId, follows: Bool = false,
                     status: Goal.Status = .active, project: String? = path, revision: Int = 3) -> Goal {
        Goal(id: id, title: title, projectPath: project, status: status, follows: follows, createdAt: Fixtures.ago(3_600), revision: revision)
    }

    /// Step 1 done by hand, 2 finished by its session, 3 waits on the user, 4 is next (after 1),
    /// 5 waits for 4.
    static var plan: GoalWithSteps {
        let one = step(1, workflow: .research, manual: .done)
        let two = step(2, title: "MCP adapter over the registry", session: "s-2", derived: .finished)
        let three = step(3, title: "Review step 2", workflow: .review, dependsOn: [two.id], session: "s-3", derived: .needsYou)
        let four = step(4, title: "SessionBrain", dependsOn: [one.id])
        let five = step(5, title: "Settings", dependsOn: [four.id])
        return GoalWithSteps(goal: goal(), steps: [one, two, three, four, five])
    }

    static func brief(_ title: String, prompt: String = "Carry out the step with care.", workflow: DelegationWorkflow = .implement,
                      agent: AgentKind? = .claude, model: String? = "opus", effort: String? = "high", mode: PermissionMode = .rules,
                      isolation: SessionIsolation = .worktree, step: UUID? = nil) -> SessionBrief {
        SessionBrief(
            title: title, prompt: prompt, workflow: workflow, agent: agent, model: model, effort: effort, mode: mode,
            isolation: isolation, stepId: step)!
    }

    static func message(_ n: Int, _ action: ThreadAction, project: String = path) -> ThreadMessage {
        ThreadMessage(
            id: Fixtures.id(950 + n), projectPath: project, role: .supervisor, body: "Here is what I propose.",
            at: Fixtures.ago(Double(200 - n)), ideaId: nil, action: action)
    }

    static func record(_ message: ThreadMessage, state: SupervisorProposal.State = .open) -> SupervisorProposal {
        var bytes = message.id.uuid
        bytes.0 = 0xAB
        return SupervisorProposal(id: UUID(uuid: bytes), messageId: message.id, action: message.action!, state: state)
    }

    /// The project page of a host that serves the assistant, with these messages in its thread
    /// and their records, and the board open with `board`.
    static func page(_ messages: [ThreadMessage], states: [SupervisorProposal.State]? = nil, board: [GoalWithSteps] = [plan],
                     signer: FakePresenceSigner? = nil, features: Set<HostFeature> = [.supervisorAssistant, .assistantEdits])
        -> (AppModel, SentMessages) {
        let model = Models.projectPage(state: ProjectFixtures.state(thread: messages))
        model.presenceSigner = signer
        model.apply(hostFeatures: features)
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        model.openBoard(projectPath: path)
        model.apply(.boardState(board))
        for (index, message) in messages.enumerated() {
            model.apply(.proposalUpdated(record(message, state: states?[index] ?? .open)))
        }
        return (model, sent)
    }

    static func sentWithoutBoard(_ sent: SentMessages) -> [ClientMessage] {
        sent.all.filter { $0 != .openBoard }
    }
}

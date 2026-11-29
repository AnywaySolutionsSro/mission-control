import Foundation
import MCProtocol

/// The board on the wire (spec §8.3): clients that opened it get the goals with their plans,
/// each step's status derived by the host (`StepStatus`), and every change after that. The
/// user's own edits (a goal, a step's mark, "Follow", removing a goal) need no proposal. Each
/// change of a goal turns its open plan drafts stale (`staleOpenPlans`). The run's tools read
/// the same derived board (`SupervisorSelfReads.board`).
extension SupervisorService {
    /// The subscribers' key of the board's clients (no project path looks like it).
    static let boardKey = "mc:board"
    static let badGoal = "a goal's title is 1 to \(BoardLimits.titleBytes) bytes"

    var boardStore: BoardStore { BoardStore(store: sessions) }

    func handleBoard(_ message: ClientMessage, client: ClientOutbox?) async -> [ServerMessage] {
        switch message {
        case .openBoard:
            guard let client else { return [.error("no client channel")] }
            subscribers[Self.boardKey, default: [:]][client.id] = client
            do {
                return BoardWire.messages(try derivedBoard())
            } catch {
                log("supervisor: cannot read the board: \(error)")
                return [.error(HostErrorText.storeFailure)]
            }
        case .saveGoal(let goal):
            return await saveGoal(goal)
        case .setStep(let id, let status):
            return changeBoard { board in
                try board.setManual(status, step: id)
                return try board.board().first { $0.steps.contains { $0.id == id } }?.goal.id
            }
        case .removeGoal(let id):
            return changeBoard { board in
                try board.remove(goal: id)
                broadcast(.goalRemoved(id), to: Self.boardKey)
                staleOpenPlans(goal: id, revision: nil)
                return nil
            }
        case .followGoal(let id, let on):
            return changeBoard { board in
                try board.setGoal(id, status: nil, follows: on)
                return id
            }
        default:
            subscribers[Self.boardKey]?[client?.id ?? UUID()] = nil
            return []
        }
    }

    /// The board with each step's derived status: from its session as the store lists it, and
    /// `proposed` while an open brief names it. (Unreviewed changes are not counted here.)
    func derivedBoard() throws -> [GoalWithSteps] {
        let plans = try boardStore.board()
        let listed = Dictionary(try sessions.sessions().map { ($0.id, $0) }) { first, _ in first }
        let proposed = Set(((try? proposals.open()) ?? []).flatMap { Self.briefs(of: $0.proposal.action) ?? [] }.compactMap(\.stepId))
        return plans.map { plan in
            GoalWithSteps(goal: plan.goal, steps: plan.steps.map { step in
                GoalStep(
                    id: step.id, goalId: step.goalId, order: step.order, title: step.title, note: step.note,
                    workflow: step.workflow, dependsOn: step.dependsOn, manual: step.manual, sessionId: step.sessionId,
                    derived: StepStatus.derived(
                        step: step, session: step.sessionId.flatMap { listed[$0] }, unreviewedChanges: 0,
                        proposalOpen: proposed.contains(step.id)))
            })
        }
    }

    /// The derived board for a run's tools: a project's goals, or (nil) every goal. None
    /// (logged) when it cannot be read.
    func boardGoals(projectPath: String?) -> [GoalWithSteps] {
        do {
            return try derivedBoard().filter { projectPath == nil || $0.goal.projectPath == projectPath }
        } catch {
            log("supervisor: a tool cannot read the board: \(error)")
            return []
        }
    }

    /// Sends the goal to the board's clients, and turns its open plan drafts stale.
    func goalChanged(_ id: UUID) {
        do {
            guard let plan = try derivedBoard().first(where: { $0.goal.id == id }) else { return }
            broadcast(.goalUpdated(plan), to: Self.boardKey)
            staleOpenPlans(goal: id, revision: plan.goal.revision)
        } catch {
            log("supervisor: cannot read a changed goal: \(error)")
        }
    }

    /// Runs one change of the board; it returns the goal it changed, if any, which is pushed.
    private func changeBoard(_ change: (BoardStore) throws -> UUID?) -> [ServerMessage] {
        do {
            if let goal = try change(boardStore) { goalChanged(goal) }
            return []
        } catch let failure as BoardStore.Failure {
            return [.error(Self.message(for: failure))]
        } catch {
            log("supervisor: cannot change the board: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
    }

    /// A new goal with no steps when no goal has the id, else the goal's new title (made
    /// against its current revision), status and "Follow". A goal never moves to another project.
    private func saveGoal(_ goal: Goal) async -> [ServerMessage] {
        guard goal.isWithinLimits else { return [.error(Self.badGoal)] }
        if let path = goal.projectPath, await project(path) == nil { return [.error(HostErrorText.unknownProject)] }
        return changeBoard { board in
            guard let current = try board.board().first(where: { $0.goal.id == goal.id }) else {
                let draft = PlanDraft(goalId: nil, goalTitle: goal.title, projectPath: goal.projectPath, steps: [], baseRevision: nil)
                _ = try board.save(draft, id: goal.id, at: clock())
                if goal.status != .active || goal.follows { try board.setGoal(goal.id, status: goal.status, follows: goal.follows) }
                return goal.id
            }
            guard current.goal.projectPath == goal.projectPath else { throw BoardStore.Failure.unknownGoal }
            if current.goal.title != goal.title { _ = try board.save(Self.retitled(current, as: goal), id: goal.id, at: clock()) }
            if current.goal.status != goal.status || current.goal.follows != goal.follows {
                try board.setGoal(goal.id, status: goal.status, follows: goal.follows)
            }
            return goal.id
        }
    }

    /// The goal's plan as a draft that keeps every step, with `goal`'s title, made against
    /// the revision `goal` carries.
    static func retitled(_ plan: GoalWithSteps, as goal: Goal) -> PlanDraft {
        let positions = Dictionary(plan.steps.enumerated().map { ($1.id, $0) }) { first, _ in first }
        let steps = plan.steps.map { step in
            DraftStep(
                stepId: step.id, title: step.title, note: step.note, workflow: step.workflow,
                dependsOn: step.dependsOn.compactMap { positions[$0] })
        }
        return PlanDraft(
            goalId: goal.id, goalTitle: goal.title, projectPath: plan.goal.projectPath, steps: steps, baseRevision: goal.revision)
    }

    static func message(for failure: BoardStore.Failure) -> String {
        switch failure {
        case .full: "the board is full: \(BoardLimits.goals) open goals, \(BoardLimits.steps) steps a plan"
        case .tooLong: "a path or a session id is out of bounds"
        case .unknownGoal: "unknown goal"
        case .unknownStep: "unknown step"
        case .changed: "the goal changed since you last saw it"
        case .cycle: "a step depends on itself"
        case .empty: "a title is empty"
        }
    }
}

import Foundation
import MCProtocol

/// The board on the wire (spec §8.3): clients that opened it get the goals with their plans,
/// each step's status derived by the host (`StepStatus`), and every change after that. The
/// user's own edits (a goal, a step's mark, "Follow", removing a goal) need no proposal. Each
/// change of a goal turns its open plan drafts stale (`staleOpenPlans`). The run's tools read
/// the same derived board (`SupervisorSelfReads.board`).
extension SupervisorService {
    /// The subscribers' key of the board's clients (no project path looks like it).
    static let boardKey = "\u{0}board"
    static let badGoal = "a goal's title is 1 to \(BoardLimits.titleBytes) bytes"

    var boardStore: BoardStore { BoardStore(store: sessions) }

    func handleBoard(_ message: ClientMessage, client: ClientOutbox?) async -> [ServerMessage] {
        switch message {
        case .openBoard:
            guard let client else { return [.error("no client channel")] }
            return await openBoard(client)
        case .saveGoal(let goal):
            return await saveGoal(goal)
        case .setStep(let id, let status):
            return await changeBoard { board in
                try board.setManual(status, step: id)
                return try board.board().first { $0.steps.contains { $0.id == id } }?.goal.id
            }
        case .removeGoal(let id):
            return await changeBoard { board in
                try board.remove(goal: id)
                broadcast(.goalRemoved(id), to: Self.boardKey)
                staleOpenPlans(goal: id, revision: nil)
                endGrants(ofGoal: id)
                return nil
            }
        case .orderGoals(let ids):
            // The goals' project must be one the host lists (a goal of no project has none). A
            // board that cannot be read refuses the order.
            let path: String?
            do {
                path = try boardStore.board().first { $0.id == ids.first }?.goal.projectPath
            } catch {
                log("supervisor: cannot read the board to order it: \(error)")
                return [.error(HostErrorText.storeFailure)]
            }
            if let path, await project(path) == nil { return [.error(HostErrorText.unknownProject)] }
            return await changeBoard { board in
                try board.order(goals: ids)
                broadcast(.goalsOrdered(ids), to: Self.boardKey)
                return nil
            }
        case .followGoal(let id, let on):
            return await changeBoard { board in
                try board.setGoal(id, status: nil, follows: on)
                return id
            }
        default:
            subscribers[Self.boardKey]?[client?.id ?? UUID()] = nil
            cancelUnwatchedReviewCounts()
            return []
        }
    }

    /// The derived board for a run's tools: a project's goals, or (nil) every goal. None
    /// (logged) when it cannot be read.
    func boardGoals(projectPath: String?) async -> [GoalWithSteps] {
        do {
            return try await derivedBoard { projectPath == nil || $0.projectPath == projectPath }
        } catch {
            log("supervisor: a tool cannot read the board: \(error)")
            return []
        }
    }

    /// The board, sent through the client's own channel: its `boardState` and the goals that
    /// did not fit it are sent before any `goalUpdated` the client can get, because it is
    /// subscribed with no wait between the last read, the subscription and the sends.
    private func openBoard(_ client: ClientOutbox) async -> [ServerMessage] {
        do {
            let review = await reviewState(for: try boardStore.board())
            let board = try derive(try boardStore.board(), review: review)
            subscribers[Self.boardKey, default: [:]][client.id] = client
            for message in BoardWire.messages(board) where !client.send(message) {
                subscribers[Self.boardKey]?[client.id] = nil
                break
            }
            return []
        } catch {
            log("supervisor: cannot read the board: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
    }

    /// Sends the goal to the board's clients, and turns its open plan drafts made against
    /// another revision stale. Only this goal is derived, and nothing waits between its last
    /// read and the staling and the push, so pushes go out in the order of the changes.
    func goalChanged(_ id: UUID) async {
        do {
            let review = await reviewState(for: try boardStore.board().filter { $0.goal.id == id })
            guard let plan = try derive(try boardStore.board().filter { $0.goal.id == id }, review: review).first else { return }
            staleOpenPlans(goal: id, revision: plan.goal.revision)
            broadcast(.goalUpdated(plan), to: Self.boardKey)
            // A grant given for a goal ends when the goal is no longer active.
            if plan.goal.status != .active { endGrants(ofGoal: id) }
        } catch {
            log("supervisor: cannot read a changed goal: \(error)")
        }
    }

    /// Runs one change of the board; it returns the goal it changed, if any, which is pushed.
    private func changeBoard(_ change: (BoardStore) throws -> UUID?) async -> [ServerMessage] {
        let changed: UUID?
        do {
            changed = try change(boardStore)
        } catch let failure as BoardStore.Failure {
            return [.error(Self.message(for: failure))]
        } catch {
            log("supervisor: cannot change the board: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
        if let changed { await goalChanged(changed) }
        return []
    }

    /// A new goal with no steps when no goal has the id, else the goal's new title (made
    /// against its current revision), status and "Follow". A goal never moves to another project.
    private func saveGoal(_ goal: Goal) async -> [ServerMessage] {
        guard goal.isWithinLimits else { return [.error(Self.badGoal)] }
        if let path = goal.projectPath, await project(path) == nil { return [.error(HostErrorText.unknownProject)] }
        return await changeBoard { board in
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
        case .partialOrder: "an order names every goal of its project, each once"
        }
    }
}

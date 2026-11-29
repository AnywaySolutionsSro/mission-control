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
                return BoardWire.messages(try await derivedBoard())
            } catch {
                log("supervisor: cannot read the board: \(error)")
                return [.error(HostErrorText.storeFailure)]
            }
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
                return nil
            }
        case .followGoal(let id, let on):
            return await changeBoard { board in
                try board.setGoal(id, status: nil, follows: on)
                return id
            }
        default:
            subscribers[Self.boardKey]?[client?.id ?? UUID()] = nil
            return []
        }
    }

    /// The board with each step's derived status: from its session as the store lists it, the
    /// files it changed that the user has not reviewed (`unreviewedFiles`), and `proposed` while
    /// an open brief record names it.
    func derivedBoard() async throws -> [GoalWithSteps] {
        let plans = try boardStore.board()
        let listed = Dictionary(try sessions.sessions().map { ($0.id, $0) }) { first, _ in first }
        let proposed = Set(((try? proposals.open()) ?? []).flatMap { Self.briefs(of: $0.proposal.action) ?? [] }.compactMap(\.stepId))
        var derived: [GoalWithSteps] = []
        for plan in plans {
            var steps: [GoalStep] = []
            for step in plan.steps {
                let session = step.sessionId.flatMap { listed[$0] }
                let unreviewed = if let session { await unreviewedFiles(session) } else { 0 }
                steps.append(GoalStep(
                    id: step.id, goalId: step.goalId, order: step.order, title: step.title, note: step.note,
                    workflow: step.workflow, dependsOn: step.dependsOn, manual: step.manual, sessionId: step.sessionId,
                    derived: StepStatus.derived(
                        step: step, session: session, unreviewedChanges: unreviewed, proposalOpen: proposed.contains(step.id))))
            }
            derived.append(GoalWithSteps(goal: plan.goal, steps: steps))
        }
        return derived
    }

    /// Kept counts of `unreviewedFiles`, per session.
    static let maxReviewCounts = 512

    /// The files a finished (`done` or `errored`) session changed since it started that the
    /// user has not reviewed: none once the review was opened after the session's last
    /// activity; else the count of its change list against the session's start (none when the
    /// list has an error, such as a folder that is not a git repository). A session the host
    /// lists no changes for counts as one, so its step needs the user. A session that still
    /// works counts none (its status decides). Counts are kept per session and last activity,
    /// so a board push runs no git again for a session that has not moved.
    func unreviewedFiles(_ session: SessionInfo) async -> Int {
        guard session.status == .done || session.status == .errored else { return 0 }
        if let opened = await app.reviewOpenedAt(session.id), opened >= session.lastActivity { return 0 }
        if let kept = reviewCounts[session.id], kept.at == session.lastActivity { return kept.files }
        guard let list = await app.changes(session.id, .sessionStart) else { return 1 }
        let files = list.error == nil ? list.totalFiles : 0
        if reviewCounts.count >= Self.maxReviewCounts { reviewCounts = [:] }
        reviewCounts[session.id] = (session.lastActivity, files)
        return files
    }

    /// The derived board for a run's tools: a project's goals, or (nil) every goal. None
    /// (logged) when it cannot be read.
    func boardGoals(projectPath: String?) async -> [GoalWithSteps] {
        do {
            return try await derivedBoard().filter { projectPath == nil || $0.goal.projectPath == projectPath }
        } catch {
            log("supervisor: a tool cannot read the board: \(error)")
            return []
        }
    }

    /// Sends the goal to the board's clients, and turns its open plan drafts stale.
    func goalChanged(_ id: UUID) async {
        do {
            guard let plan = try await derivedBoard().first(where: { $0.goal.id == id }) else { return }
            staleOpenPlans(goal: id, revision: plan.goal.revision)
            broadcast(.goalUpdated(plan), to: Self.boardKey)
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
        }
    }
}

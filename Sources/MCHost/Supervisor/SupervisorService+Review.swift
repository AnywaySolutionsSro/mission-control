import Foundation
import MCProtocol

/// The derived board (spec §8.3, AR14): each step's status from its session, the files the
/// session changed that the user has not reviewed, and whether an open brief names it.
///
/// Deriving runs in two phases. The first may wait: it reads when each finished session's
/// review was last opened. The second does not: it reads the board, the sessions and the open
/// records again and derives from them, so a caller that pushes or stales from its result
/// does so with no wait between its read and its act. Git never runs on that path: a count
/// not known yet reads as one unreviewed file (the step needs the user), a background count
/// starts (`startReviewCount`), and the goals it changes are pushed once it arrives.
extension SupervisorService {
    /// What a session has left to review, with the last activity it was counted at.
    typealias ReviewState = [String: (at: Date, files: Int)]

    /// The derived board of the goals `keep` takes.
    func derivedBoard(where keep: (Goal) -> Bool = { _ in true }) async throws -> [GoalWithSteps] {
        let review = await reviewState(for: try boardStore.board().filter { keep($0.goal) })
        return try derive(try boardStore.board().filter { keep($0.goal) }, review: review)
    }

    /// Phase one: for each finished session linked to these plans' open goals, nothing to
    /// review once its review was opened after its last activity, else its kept count, else
    /// one (and its count is queued). A closed goal's sessions are not counted.
    func reviewState(for plans: [GoalWithSteps]) async -> ReviewState {
        let linked = Set(plans.filter { Self.isOpen($0.goal) }.flatMap(\.steps).compactMap(\.sessionId))
        guard !linked.isEmpty else { return [:] }
        let finished = ((try? sessions.sessions()) ?? []).filter { linked.contains($0.id) && Self.isFinished($0) }
        var state: ReviewState = [:]
        for session in finished {
            if let opened = await app.reviewOpenedAt(session.id), opened >= session.lastActivity {
                state[session.id] = (session.lastActivity, 0)
            } else if let files = reviewCounts.files(of: session.id, at: session.lastActivity) {
                state[session.id] = (session.lastActivity, files)
            } else {
                startReviewCount(session)
                state[session.id] = (session.lastActivity, 1)
            }
        }
        return state
    }

    /// Phase two, with no wait: the plans with each step's derived status. In an open goal, a
    /// finished session whose review state is missing, or was taken at another last activity,
    /// counts as one unreviewed file (the placeholder until its count arrives); in a closed
    /// goal it counts none.
    func derive(_ plans: [GoalWithSteps], review: ReviewState) throws -> [GoalWithSteps] {
        let listed = Dictionary(try sessions.sessions().map { ($0.id, $0) }) { first, _ in first }
        let proposed = Set(openRecords().flatMap { Self.briefs(of: $0.proposal.action) ?? [] }.compactMap(\.stepId))
        return plans.map { plan in
            GoalWithSteps(goal: plan.goal, steps: plan.steps.map { step in
                let session = step.sessionId.flatMap { listed[$0] }
                let placeholder = Self.isOpen(plan.goal) ? 1 : 0
                let unreviewed = session.map { session in
                    review[session.id].flatMap { $0.at == session.lastActivity ? $0.files : nil }
                        ?? (Self.isFinished(session) ? placeholder : 0)
                } ?? 0
                return GoalStep(
                    id: step.id, goalId: step.goalId, order: step.order, title: step.title, note: step.note,
                    workflow: step.workflow, dependsOn: step.dependsOn, manual: step.manual, sessionId: step.sessionId,
                    derived: StepStatus.derived(
                        step: step, session: session, unreviewedChanges: unreviewed, proposalOpen: proposed.contains(step.id)))
            })
        }
    }

    /// The open records, or none (logged) when they cannot be read.
    func openRecords() -> [ProposalStore.Record] {
        do {
            return try proposals.open()
        } catch {
            log("supervisor: cannot read the open proposals: \(error)")
            return []
        }
    }

    static func isFinished(_ session: SessionInfo) -> Bool {
        session.status == .done || session.status == .errored
    }

    static func isOpen(_ goal: Goal) -> Bool {
        !BoardStore.closed.contains(goal.status)
    }

    // MARK: - Counting in the background

    /// Counts at most this many sessions at once, each a git process or two.
    static let maxReviewCountsInFlight = 3

    /// Queues the count of the session's changed files against its start
    /// (`SupervisorAppAccess.changes`), once per session; at most `maxReviewCountsInFlight`
    /// run at a time. None when the list has an error (a folder that is not a git repository);
    /// one when the host gives no list.
    func startReviewCount(_ session: SessionInfo) {
        guard reviewTasks[session.id] == nil, !reviewQueue.contains(where: { $0.id == session.id }) else { return }
        reviewQueue.append(session)
        pumpReviewCounts()
    }

    /// Starts queued counts while fewer than `maxReviewCountsInFlight` run.
    private func pumpReviewCounts() {
        while reviewTasks.count < Self.maxReviewCountsInFlight, !reviewQueue.isEmpty {
            let session = reviewQueue.removeFirst()
            let (changes, generation) = (app.changes, reviewGeneration)
            reviewTasks[session.id] = Task { [weak self] in
                let list = await changes(session.id, .sessionStart)
                guard !Task.isCancelled else { return }
                let files = list.map { $0.error == nil ? $0.totalFiles : 0 } ?? 1
                await self?.reviewCountArrived(session, files: files, generation: generation)
            }
        }
    }

    /// Drops the queued counts and cancels those running; what they find is not kept.
    func cancelReviewCounts() {
        reviewGeneration += 1
        reviewQueue.removeAll()
        for task in reviewTasks.values { task.cancel() }
        reviewTasks.removeAll()
    }

    /// Cancels the counts when nothing needs them: no client has the board open and no run
    /// is in flight (a run's tools read the board).
    func cancelUnwatchedReviewCounts() {
        guard subscribers[Self.boardKey]?.isEmpty ?? true, runs.isEmpty else { return }
        cancelReviewCounts()
    }

    /// Keeps the count; when there is nothing to review, the goals the session's steps belong
    /// to change (their steps read finished now) and are pushed.
    func reviewCountArrived(_ session: SessionInfo, files: Int, generation: Int) async {
        guard generation == reviewGeneration else { return }
        reviewTasks[session.id] = nil
        reviewCounts.set(session.id, at: session.lastActivity, files: files)
        pumpReviewCounts()
        guard files == 0 else { return }
        let plans: [GoalWithSteps]
        do {
            plans = try boardStore.board()
        } catch {
            log("supervisor: cannot read the board after a review count: \(error)")
            return
        }
        for plan in plans where plan.steps.contains(where: { $0.sessionId == session.id }) {
            await goalChanged(plan.goal.id)
        }
    }

    /// Test hook: waits for every review count in flight.
    func waitForReviewCounts() async {
        while let task = reviewTasks.values.first {
            await task.value
        }
    }
}

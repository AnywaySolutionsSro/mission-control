import CryptoKit
import Foundation
import MCProtocol

/// The event inbox and wakes (assistant spec §6.3, §8.5, AR18). Each initiative tick looks at
/// the board's active goals with their derived status and the sessions the host lists
/// (`followTick`): what changed becomes events in the goal's thread. The next turn of that
/// thread takes them as one fenced block. For a goal the user follows, news may also start a
/// wake: a chat turn with origin `event`, under `WakePolicy`, whose answer is one feed item.
/// A wake reads and may propose a card; it never acts, takes focus or pushes a thread message.
extension SupervisorService {
    /// The feed kinds a wake posts.
    static let wakeKinds: [Suggestion.Kind] = [.stepReady, .reviewReady]

    /// A goal a wake is for, with the feed item its answer becomes.
    struct WakeGoal: Sendable, Equatable {
        let id: UUID
        let title: String
        let projectPath: String
        let kind: Suggestion.Kind
        /// The goal's step states when the wake was decided (`stateFacts`): a dismissal holds
        /// while they stay the same.
        let facts: String
    }

    /// The thread a goal's events go to: its project's, or the panel's for a goal of no project.
    static func thread(of goal: Goal) -> ThreadKey {
        goal.projectPath.map(ThreadKey.project) ?? .global
    }

    /// One look at the board (from `initiativeTick`): new events go to their threads, the feed
    /// drops the items of goals no longer followed, and the goals with news may be woken.
    func followTick() async {
        let plans: [GoalWithSteps]
        let listed: [SessionInfo]
        do {
            plans = try await derivedBoard { $0.status == .active }
            listed = try sessions.sessions()
        } catch {
            log("supervisor: the event inbox cannot read the board: \(error)")
            return
        }
        let now = clock()
        for (goal, event) in followWatch.observe(plans, sessions: listed) {
            inbox.add(event, thread: Self.thread(of: goal), at: now)
            if event.wakes { followWatch.wanted[goal.id] = Self.thread(of: goal) }
        }
        let goals = plans.filter { $0.goal.follows }.map { Self.wakeGoal($0, sessions: listed) }
        do {
            try SuggestionStore(store: sessions).retire(
                kinds: Self.wakeKinds, keeping: Set(goals.compactMap { $0.map(Self.feedId) }), now: now)
        } catch {
            log("supervisor: cannot tidy the feed of followed goals: \(error)")
        }
        await wake(goals.compactMap { $0 }, plans: plans, now: now)
        pushChangedFeeds()
    }

    /// Starts at most one wake per project for the followed goals with news that `WakePolicy`
    /// admits, within the day's cap. A goal whose feed item the user dismissed for the same
    /// step states is not woken. A project the Supervisor is busy with waits for a later tick.
    private func wake(_ candidates: [WakeGoal], plans: [GoalWithSteps], now: Date) async {
        let waiting = candidates.filter { followWatch.wanted[$0.id] != nil }
        guard !waiting.isEmpty else { return }
        let budget = BudgetView(await budget().state)
        var today: Int
        do {
            today = try ledger.eventRuns(since: calendar.startOfDay(for: now))
        } catch {
            log("supervisor: cannot count today's wakes: \(error)")
            return
        }
        let due = waiting.filter { candidate in
            plans.contains { plan in
                plan.goal.id == candidate.id && WakePolicy.decide(
                    goal: plan.goal, lastWake: followWatch.lastWake[candidate.id], wakesToday: today, budget: budget, now: now)
            }
        }
        for (path, group) in Dictionary(grouping: due, by: \.projectPath).sorted(by: { $0.key < $1.key }) {
            let fresh = group.filter { !dismissed($0) }
            for goal in group where !fresh.contains(goal) { followWatch.wanted[goal.id] = nil }
            guard !fresh.isEmpty, today < WakePolicy.maxPerDay, let project = await project(path),
                  await refusal(path: path, origin: .event) == nil
            else { continue }
            // From the refusal to the launch nothing suspends.
            guard launch(.wake(fresh), project: project, origin: .event, client: nil).isEmpty else { continue }
            today += 1
            for goal in fresh { followWatch.lastWake[goal.id] = now }
        }
    }

    /// Whether the user dismissed the goal's feed item for these step states (a store failure
    /// reads as dismissed: nothing is spent on it).
    private func dismissed(_ goal: WakeGoal) -> Bool {
        do {
            return try SuggestionStore(store: sessions).isDismissed(Self.feedId(goal), facts: goal.facts)
        } catch {
            log("supervisor: cannot read the feed of a followed goal: \(error)")
            return true
        }
    }

    static func feedId(_ goal: WakeGoal) -> String {
        Suggestion.id(kind: goal.kind, subject: goal.id.uuidString)
    }

    /// The wake goal of a followed plan of a project (none for a goal of no project): review
    /// ready when a step still to do needs the user and its session ended its turn, ended or
    /// is gone; else step ready.
    static func wakeGoal(_ plan: GoalWithSteps, sessions: [SessionInfo]) -> WakeGoal? {
        guard let path = plan.goal.projectPath else { return nil }
        let status = statuses(sessions)
        let review = plan.steps.contains { step in
            guard step.manual == .todo, step.derived == .needsYou, let id = step.sessionId else { return false }
            return status[id].map { [.done, .idle, .errored].contains($0) } ?? true
        }
        return WakeGoal(
            id: plan.goal.id, title: plan.goal.title, projectPath: path, kind: review ? .reviewReady : .stepReady,
            facts: stateFacts(plan.steps))
    }

    /// Each listed session's status by id (the first, for an id listed twice).
    static func statuses(_ sessions: [SessionInfo]) -> [String: SessionStatus] {
        var byId: [String: SessionStatus] = [:]
        for session in sessions where byId[session.id] == nil { byId[session.id] = session.status }
        return byId
    }

    /// A digest of the steps' states (id, mark and derived status, in order): equal exactly
    /// when the plan stands where it stood.
    static func stateFacts(_ steps: [GoalStep]) -> String {
        let states = steps.sorted { $0.order < $1.order }.map { "\($0.id.uuidString):\($0.manual.rawValue):\($0.derived?.rawValue ?? "-")" }
        return SHA256.hash(data: Data(states.joined(separator: ",").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - After a wake

    /// The wake's answer as one feed item per goal, posted through the feed's store. Its text
    /// is the model's: cleaned to one line and bounded by the store.
    func postWake(_ goals: [WakeGoal], answer: String) {
        let detail = SupervisorText.line(answer, maxBytes: SuggestionStore.maxDetailBytes)
        for goal in goals {
            let label = goal.kind == .reviewReady ? "ready for review" : "the next step is ready"
            let fact = SuggestionFact(
                kind: goal.kind, subject: goal.id.uuidString, projectPath: goal.projectPath,
                title: SupervisorText.line(goal.title, maxBytes: BoardLimits.titleBytes) + ": " + label,
                detail: detail.isEmpty ? label : detail, urgency: .info, facts: goal.facts, action: .none)
            do {
                try SuggestionStore(store: sessions).post(fact, now: clock())
            } catch {
                log("supervisor: cannot post a wake's answer to the feed: \(error)")
            }
        }
        pushChangedFeeds()
    }

    /// The thread's pending events, taken for its next turn; its goals' news is told.
    func takeEvents(_ thread: ThreadKey) -> [EventInbox.Entry] {
        followWatch.told(thread)
        return inbox.drain(thread)
    }

    /// A proposal record that settled is an event of its thread.
    func noteSettled(_ record: ProposalStore.Record) {
        guard let outcome = SupervisorEvent.Outcome(record.proposal.state) else { return }
        inbox.add(.proposal(id: record.proposal.id, outcome: outcome), thread: ThreadKey(projectPath: record.thread), at: clock())
    }
}

extension SupervisorStore {
    /// How many runs with origin `event` (wakes) started at or after `since`.
    func eventRuns(since: Date) throws -> Int {
        try store.withDatabase { db in
            try db.query(
                "SELECT COUNT(*) FROM supervisor_runs WHERE origin = ? AND started_at >= ?",
                [.text(SupervisorRunOrigin.event.rawValue), .real(since.timeIntervalSince1970)]
            ) { Int($0.int(0)) }[0]
        }
    }
}

import Foundation
import MCProtocol

/// Standing grants in use (assistant spec §7, owner decision §16.2). Only the user gives one:
/// `giveGrant` comes from a client, needs `SupervisorConfig.grantsEnabled`, and from a laptop a
/// presence proof the engine checks first. The brain only ever proposes (`propose_grant` makes a
/// card). A proposal is carried out under a grant only through `GrantExecutor.perform`.
///
/// Every client that opened the grants (`openGrants`) gets `grants` on every change: the chip
/// and the "by Supervisor" sessions. A grant ends by itself when it expires, when its goal is
/// closed or removed, when its project is no longer listed, when three sessions it started
/// ended `errored`, and when grants are switched off; each such end is a revoke in
/// the audit.
extension SupervisorService {
    static let grantsKey = "\u{0}grants"
    static let grantsOff = "grants are off; turn them on in Settings › Supervisor"
    static let grantPresence = "confirm on this Mac to give a grant"
    static let grantAlreadyLive = "this project already has a live grant of that kind; revoke it first"
    static let grantGoalUnknown = "that goal is not an open goal of this project"
    static let grantNotGiven = "the grant could not be given"
    /// Sessions a grant started that ended `errored` before it ends by itself.
    static let erroredSessionsToEnd = 3

    var grantStore: GrantStore { GrantStore(store: sessions) }

    func handleGrants(_ message: ClientMessage, client: ClientOutbox?) async -> [ServerMessage] {
        switch message {
        case .openGrants:
            guard let client else { return [.error("no client channel")] }
            subscribers[Self.grantsKey, default: [:]][client.id] = client
            await sweepGrants()
            return [.grants(grantsState())]
        case .giveGrant(let draft, _):
            return await give(draft)
        case .revokeGrants(let id, let interrupt):
            return await revokeGrants(id, interruptSessions: interrupt)
        case .auditEntries:
            return [.auditEntries(grantActivity())]
        default:
            return [.error("not a grant message")]
        }
    }

    // MARK: - Giving and revoking

    /// The user's grant: refused while grants are off, for a project the host does not list, or
    /// for a goal that is not an active goal of that project; one live grant of each kind per
    /// project (`GrantStore.Failure.alreadyLive`).
    private func give(_ draft: GrantDraft) async -> [ServerMessage] {
        guard config.grantsEnabled else { return [.error(Self.grantsOff)] }
        guard await project(draft.projectPath) != nil else { return [.error(HostErrorText.unknownProject)] }
        do {
            if let goal = draft.goalId {
                let found = try boardStore.board().first { $0.goal.id == goal }?.goal
                guard let found, found.projectPath == draft.projectPath, found.status == .active else {
                    return [.error(Self.grantGoalUnknown)]
                }
            }
            _ = try grantStore.give(draft, id: UUID(), at: clock())
        } catch GrantStore.Failure.alreadyLive {
            return [.error(Self.grantAlreadyLive)]
        } catch {
            log("supervisor: cannot give a grant: \(error)")
            return [.error(Self.grantNotGiven)]
        }
        broadcastGrants()
        return []
    }

    /// Revokes grant `id` (every grant when nil). With `interruptSessions`, the working sessions
    /// the revoked grants could message or control are interrupted too, as the user's request.
    private func revokeGrants(_ id: UUID?, interruptSessions: Bool) async -> [ServerMessage] {
        let now = clock()
        let ending: [SupervisorGrant]
        do {
            ending = try grantStore.live(now: now).filter { id == nil || $0.id == id }
            _ = try grantStore.revoke(id, at: now)
        } catch {
            log("supervisor: cannot revoke grants: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
        broadcastGrants()
        guard interruptSessions else { return [] }
        // The user's own request, sent through the same checked path (`performGranted` interrupts
        // only a working session); the grant named is the one that covered the session.
        var interrupted: Set<String> = []
        for grant in ending {
            for session in ownSessions(of: [grant]).sorted() where interrupted.insert(session).inserted {
                guard await app.sessionState(session)?.session.status == .working else { continue }
                _ = await grantRequests.send(.interrupt(sessionId: session), grant.id)
            }
        }
        return []
    }

    /// Ends grants by themselves, as revokes in the audit, and says why in the log.
    func endGrants(_ grants: [SupervisorGrant], because reason: String) {
        guard !grants.isEmpty else { return }
        for grant in grants {
            do {
                _ = try grantStore.revoke(grant.id, at: clock())
                log("supervisor: a grant ended: \(reason)")
            } catch {
                log("supervisor: cannot end a grant (\(reason)): \(error)")
            }
        }
        broadcastGrants()
    }

    /// Every live grant ends: grants were switched off.
    func endAllGrants(because reason: String) {
        endGrants((try? grantStore.live(now: clock())) ?? [], because: reason)
    }

    /// The grants given for `goal` end: it was closed or removed.
    func endGrants(ofGoal goal: UUID) {
        endGrants(((try? grantStore.live(now: clock())) ?? []).filter { $0.goalId == goal }, because: "its goal was closed")
    }

    // MARK: - Sweeping

    /// Writes the `expired` rows of grants that ran out, and ends grants whose project is no
    /// longer listed or which started three sessions that ended `errored`. Pushes the grants
    /// when anything changed.
    func sweepGrants() async {
        do {
            if try !grantStore.expire(now: clock()).isEmpty { broadcastGrants() }
            let live = try grantStore.live(now: clock())
            guard !live.isEmpty else { return }
            if let listed = await projects().map({ Set($0.map(\.path)) }) {
                endGrants(live.filter { !listed.contains($0.projectPath) }, because: "its project is no longer listed")
            }
            var errored: [SupervisorGrant] = []
            for grant in live where await erroredSessions(of: grant) >= Self.erroredSessionsToEnd {
                errored.append(grant)
            }
            endGrants(errored, because: "three of its sessions ended with an error")
        } catch {
            log("supervisor: cannot sweep the grants: \(error)")
        }
    }

    /// How many sessions started under `grant` the engine lists as `errored`.
    private func erroredSessions(of grant: SupervisorGrant) async -> Int {
        let started = ((try? proposals.startedBriefs(thread: grant.projectPath)) ?? [])
            .filter { $0.record.proposal.doneBy == .grant(grant.id) }
        var count = 0
        for item in started where await app.sessionState(item.sessionId)?.session.status == .errored {
            count += 1
        }
        return count
    }

    // MARK: - The gate

    /// Whether a grant covers `action` in `project` now (`GrantGate.evaluate`): never while grants
    /// are off, for the panel's thread, for a project the host does not list, or when the store
    /// cannot be read. Codex folders are never taken as trusted and the project's default model
    /// and effort are not known, so only a Claude Code brief that names neither is covered.
    func grantVerdict(for action: ThreadAction, project: String) async -> GrantGate.Verdict {
        guard config.grantsEnabled, project != Self.globalKey, await self.project(project) != nil else { return .card }
        let budget = BudgetView(await budget().state)
        do {
            let now = clock()
            let started = try proposals.startedBriefs(thread: project)
            let goals = try Self.goalsOfSteps(boardStore.board())
            let context = GrantContext(
                project: project, ownSessions: { Self.ownSessions(of: $0, started: started, goals: goals) },
                goalOfStep: { goals[$0] }, codexTrusted: false, defaultModel: nil, defaultEffort: nil)
            return GrantGate.evaluate(
                action, context: context, grants: try grantStore.live(now: now), usage: try grantStore.usage(now: now),
                budget: budget, enabled: true, now: now)
        } catch {
            log("supervisor: cannot ask the grant gate: \(error)")
            return .card
        }
    }

    static func goalsOfSteps(_ board: [GoalWithSteps]) -> [UUID: UUID] {
        Dictionary(board.flatMap { plan in plan.steps.map { ($0.id, plan.goal.id) } }, uniquingKeysWith: { first, _ in first })
    }

    /// The sessions `grant` may message or control: of its project, started from a brief, and
    /// for a grant given for a goal, a brief of one of that goal's steps (from a card or under a
    /// grant); for a grant with no goal, a brief started under a grant. Never a session the
    /// user started without a brief.
    static func ownSessions(of grant: SupervisorGrant, started: [ProposalStore.StartedBrief], goals: [UUID: UUID]) -> Set<String> {
        Set(started.filter { item in
            guard item.record.thread == grant.projectPath else { return false }
            guard let goal = grant.goalId else {
                if case .grant? = item.record.proposal.doneBy { return true }
                return false
            }
            let briefs = briefs(of: item.record.proposal.action) ?? []
            return briefs.indices.contains(item.brief) && briefs[item.brief].stepId.flatMap { goals[$0] } == goal
        }.map(\.sessionId))
    }

    /// The sessions any of `grants` may message or control.
    private func ownSessions(of grants: [SupervisorGrant]) -> Set<String> {
        let goals = (try? Self.goalsOfSteps(boardStore.board())) ?? [:]
        return grants.reduce(into: Set<String>()) { all, grant in
            let started = (try? proposals.startedBriefs(thread: grant.projectPath)) ?? []
            all.formUnion(Self.ownSessions(of: grant, started: started, goals: goals))
        }
    }

    // MARK: - What clients see

    /// Whether grants are on, the live grants, and the sessions started under a grant.
    func grantsState() -> GrantsState {
        do {
            let sessions = try proposals.startedBriefs(thread: nil).filter { item in
                if case .grant? = item.record.proposal.doneBy { return true }
                return false
            }.map(\.sessionId)
            return GrantsState(enabled: config.grantsEnabled, live: try grantStore.live(now: clock()), sessions: sessions)
        } catch {
            log("supervisor: cannot read the grants: \(error)")
            return GrantsState(enabled: config.grantsEnabled, live: [], sessions: [])
        }
    }

    func broadcastGrants() {
        broadcast(.grants(grantsState()), to: Self.grantsKey)
    }

    /// The audit, newest first, with each row's grant; a row whose grant cannot be read is left out.
    func grantActivity() -> [GrantActivity] {
        do {
            let entries = try AuditStore(store: sessions).latest(limit: AuditStore.maxRead)
            let grants = Dictionary(
                try grantStore.grants(ids: entries.map(\.grantId)).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return entries.compactMap { entry in
                grants[entry.grantId].map {
                    GrantActivity(kind: GrantActivity.Kind(rawValue: entry.kind.rawValue) ?? .unknown, at: entry.at, grant: $0, proposalId: entry.proposalId)
                }
            }
        } catch {
            log("supervisor: cannot read the grants' audit: \(error)")
            return []
        }
    }
}

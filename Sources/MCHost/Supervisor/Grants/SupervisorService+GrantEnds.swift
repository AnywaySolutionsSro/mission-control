import Foundation
import MCProtocol

/// How standing grants end by themselves (assistant spec §7.3.5), and whether one may still act.
/// Each end is a revoke in the audit, with its reason in the log.
extension SupervisorService {
    static let grantEnded = "the grant ended before this was carried out"

    /// Whether grant `id` may still act now: grants are switched on, and the grant is live (given,
    /// not expired, never revoked, no `expired` row). A store that cannot be read says no. Asked
    /// again at each step after the gate: the claim of a start, the engine's last moment before a
    /// message or control, and just before a start's agent launches.
    public func grantMayAct(_ id: UUID) -> Bool {
        guard config.grantsEnabled else { return false }
        do {
            return try grantStore.live(now: clock()).contains { $0.id == id }
        } catch {
            log("supervisor: cannot read the grants to check one: \(error)")
            return false
        }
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

    /// Every live grant ends: grants are switched off (or about to be switched on again).
    func endAllGrants(because reason: String) {
        endGrants(liveGrantsToEnd(reason), because: reason)
    }

    /// The grants given for `goal` end: it was closed or removed.
    func endGrants(ofGoal goal: UUID) {
        let reason = "its goal was closed"
        endGrants(liveGrantsToEnd(reason).filter { $0.goalId == goal }, because: reason)
    }

    /// The live grants, or none (logged) when the store cannot be read.
    private func liveGrantsToEnd(_ reason: String) -> [SupervisorGrant] {
        do {
            return try grantStore.live(now: clock())
        } catch {
            log("supervisor: cannot read the grants to end them (\(reason)): \(error)")
            return []
        }
    }

    /// Writes the `expired` rows of grants that ran out; ends every live grant while grants are
    /// switched off, and grants whose project is no longer listed or which started three sessions
    /// seen ending `errored`. Pushes the grants when anything changed.
    func sweepGrants() async {
        do {
            if try !grantStore.expire(now: clock()).isEmpty { broadcastGrants() }
            guard config.grantsEnabled else { return endAllGrants(because: "grants are switched off") }
            let live = try grantStore.live(now: clock())
            guard !live.isEmpty else { return }
            if let listed = await projects().map({ Set($0.map(\.path)) }) {
                endGrants(live.filter { !listed.contains($0.projectPath) }, because: "its project is no longer listed")
            }
            var errored: [SupervisorGrant] = []
            for grant in live where try await erroredSessions(of: grant) >= Self.erroredSessionsToEnd {
                errored.append(grant)
            }
            endGrants(errored, because: "three of its sessions ended with an error")
        } catch {
            log("supervisor: cannot sweep the grants: \(error)")
        }
    }

    /// How many sessions started under `grant` were ever seen ending `errored`: each one the engine
    /// lists as `errored` now is noted for good (`GrantStore.noteErrored`), so a session removed
    /// since still counts.
    private func erroredSessions(of grant: SupervisorGrant) async throws -> Int {
        let started = try proposals.startedBriefs(thread: grant.projectPath).filter { $0.record.proposal.doneBy == .grant(grant.id) }
        for item in started where await app.sessionState(item.sessionId)?.session.status == .errored {
            try grantStore.noteErrored(grant.id, sessionId: item.sessionId, at: clock())
        }
        return try grantStore.erroredCount(grant.id)
    }
}

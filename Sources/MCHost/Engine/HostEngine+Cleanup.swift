import Foundation
import MCProtocol

/// Cleaning up after sessions that ended on their own, settings files nobody owns and
/// decision history past its retention.
extension HostEngine {
    /// How often `maintain()` compares the stored sessions with tmux.
    public static let reconcileInterval: Duration = .seconds(5)
    /// A session whose last activity is more recent than this is never reconciled away:
    /// `startSession` stores a session before tmux has created it.
    public static let sessionStartGrace: TimeInterval = 30
    /// Resolved decisions are kept this long after they were decided.
    public static let decisionRetention: TimeInterval = 30 * 24 * 60 * 60
    /// How often `maintain()` prunes decisions.
    public static let pruneInterval: TimeInterval = 24 * 60 * 60

    /// Every stored session that tmux no longer has (claude exited or crashed, or its tmux
    /// session was closed) and that is past `sessionStartGrace` gets the same cleanup as
    /// `retire`: its pending decisions expire, then its row and settings file go and
    /// clients hear `sessionRemoved`. A session whose agent reported `SessionEnd` skips the
    /// grace. A tmux server that is not running has no sessions. Interrupted sessions have
    /// no tmux session by definition and stay until resumed or retired. Then the terminal
    /// hand-offs are reconciled with the same list (`reconcileTerminals`), and the terminal
    /// sessions from before the update are listed again while there are any
    /// (`refreshLingering`).
    /// Returns the ids of the sessions removed.
    @discardableResult
    func reconcileSessions() async throws -> [String] {
        let live = Set(try await tmux.list())
        let now = clock()
        var removed: [String] = []
        var failure: (any Error)?
        do {
            // A driven session has no tmux session: its driver says when its agent is gone.
            for session in try store.sessions()
            where session.drive == nil && !live.contains(session.name) && session.status != .interrupted {
                // A session that reported its end needs no start grace: its agent has exited.
                guard endedSessions.contains(session.id)
                        || now.timeIntervalSince(session.lastActivity) >= Self.sessionStartGrace
                else { continue }
                try await end(session)
                removed.append(session.id)
            }
        } catch {
            failure = error
        }
        // A terminal that ended by itself returns, and a window beside a driven session is
        // closed, whatever became of the sessions above.
        await reconcileTerminals(live: live)
        // Terminal sessions from before the update that ended by themselves leave the list.
        await refreshLingering()
        if let failure { throw failure }
        return removed
    }

    func end(_ session: SessionInfo) async throws {
        try expirePending(of: session, reason: Self.expiredReason)
        try await remove(session)
        // Its worktree is settled now: removed when nothing in it is unsaved, kept otherwise.
        await git.sessionEnded(session.id)
        log("host: session \(session.id) ended (tmux has no \(session.name)); cleaned up")
    }

    /// Expires the session's pending decisions. Nothing is written to its agent: whoever
    /// calls this knows the agent no longer waits (`expireDecisions`).
    func expirePending(of session: SessionInfo, reason: String) throws {
        for decision in try store.pendingDecisions() where decision.sessionId == session.id {
            try store.expire(id: decision.id, at: clock(), reason: reason)
            if let expired = try store.decision(id: decision.id) {
                try emit(.decisionResolved(expired))
            }
        }
    }

    /// Runs until its task is cancelled: every `interval` reconciles sessions with tmux,
    /// and once `pruneInterval` has passed on the engine's clock, prunes decisions.
    /// Failures are logged and retried on the next tick.
    public func maintain(every interval: Duration = HostEngine.reconcileInterval) async {
        var lastPrune = clock()
        var lastSweep = clock()
        while (try? await Task.sleep(for: interval)) != nil {
            do {
                try await reconcileSessions()
            } catch {
                log("host: reconciling sessions with tmux failed: \(error)")
            }
            await checkStalledSessions()
            lifecycleTick()
            await sweepAttachmentsIfDue()
            await housekeepIfDue()
            if clock().timeIntervalSince(lastSweep) >= Self.worktreeSweepInterval {
                await sweepWorktrees()
                lastSweep = clock()
            }
            if clock().timeIntervalSince(lastPrune) >= Self.pruneInterval {
                pruneDecisions()
                lastPrune = clock()
            }
        }
    }

    /// Deletes settings files no stored session owns. Only safe while no session is being
    /// started (its file is written before its row), so only `start()` calls it.
    func removeOrphanSettings() {
        do {
            let owned = Set(try store.sessions().map(\.id))
            for id in try paths.removeOrphanSettings(keeping: owned) {
                log("host: removed the orphaned settings of session \(id)")
            }
        } catch {
            log("host: removing orphaned settings failed: \(error)")
        }
    }

    /// Deletes resolved decisions older than `decisionRetention`; pending ones stay.
    func pruneDecisions() {
        do {
            let cutoff = clock().addingTimeInterval(-Self.decisionRetention)
            let pruned = try store.pruneDecisions(resolvedBefore: cutoff)
            // The agent requests of decisions that are gone go with them (`Store+Durable`).
            try store.pruneRequestLinks()
            if pruned > 0 {
                log("host: pruned \(pruned) decisions resolved before \(cutoff)")
            }
        } catch {
            log("host: pruning decisions failed: \(error)")
        }
    }
}

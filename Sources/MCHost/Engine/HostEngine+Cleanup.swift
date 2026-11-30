import Foundation
import MCProtocol

/// Reconciling with tmux what runs in terminals, the data folder's leftovers of the terminal
/// engine and decision history past its retention.
extension HostEngine {
    /// How often `maintain()` compares the terminal windows with tmux.
    public static let reconcileInterval: Duration = .seconds(5)
    /// Resolved decisions are kept this long after they were decided.
    public static let decisionRetention: TimeInterval = 30 * 24 * 60 * 60
    /// How often `maintain()` prunes decisions.
    public static let pruneInterval: TimeInterval = 24 * 60 * 60

    /// Lists tmux's sessions once, then reconciles the terminal hand-offs with that list
    /// (`reconcileTerminals`: a terminal that ended by itself returns, a window beside a
    /// driven session is closed), and lists the terminal sessions from before the update
    /// again while there are any (`refreshLingering`). A tmux server that is not running
    /// has no sessions. No session is removed here: a driven session's driver says when
    /// its agent is gone.
    func reconcileSessions() async throws {
        let live = Set(try await tmux.list())
        await reconcileTerminals(live: live)
        await refreshLingering()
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

    /// Runs until its task is cancelled: every `interval` reconciles the terminals with tmux,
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
            lifecycleTick()
            usageProbeTick()
            // Previews hold the user's secrets: none outlives its five minutes.
            mcpConfig.purgeExpired()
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

    /// Removes what the terminal engine of earlier builds left in the data folder
    /// (`HostPaths.removeOldEngineFiles`). Nothing of it is in use: no session has a settings
    /// file and nothing serves the hook socket.
    func removeOldEngineFiles() {
        let removed = paths.removeOldEngineFiles()
        if !removed.isEmpty {
            log("host: removed \(removed.count) files the terminal engine left in the data folder")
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

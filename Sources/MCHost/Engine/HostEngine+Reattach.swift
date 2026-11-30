import Foundation
import MCProtocol

/// The host's start with brokers (spec §6a.2, start-up steps 1–6): what each entry of
/// `<data>/agents` means for the stored sessions, and how a session whose agent ran on
/// without the host is restored.
///
/// - **Live broker:** attached; its journal is replayed and restored. The session shows the
///   state it is really in, and its open approvals are the cards it had.
/// - **Incompatible broker:** drained (`drain`), then read as a dead one.
/// - **Dead broker:** its agent, when it still runs, is reaped by verified identity; its
///   journal is read through the same restore path, the session is interrupted with a
///   notice, and the folder is deleted.
/// - **Unreachable:** shown, never stopped, reaped or relaunched. So is a session whose
///   folder the scan did not judge (beyond `BrokerScanner.maxFolders`, or an `agents`
///   folder that cannot be read).
/// - **Untrusted folder** (`BrokerScan.invalid` named like a stored session): shown with
///   `untrustedFolderNotice`, never reaped or relaunched; "End session" stops the agent the
///   store recorded (`reapRecorded`).
/// - **Broker without a session:** stopped, and its folder deleted.
/// - **Session without a broker:** cold, as after a reboot: a turn that ran is interrupted,
///   and the agent starts on the session's conversation at its first input.
extension HostEngine {
    static let brokerDiedNotice = "The agent's helper process ended while Octopod was away. Send a message or resume the session to continue."
    static let notReattachedNotice = "Octopod could not re-attach to this session's agent. It was left as it is."
    /// What a read of a dead broker's journal fails with when it reached the journal's end
    /// and found no handshake in it: there is nothing more to read.
    static let readToItsEnd: [AgentFailure] = [
        .handshakeFailed(noReadyStep), .handshakeFailed(ClaudeSession.noHandshake), .handshakeFailed(CodexSession.noHandshake),
    ]
    static let agentsUnreadableNotice = "Octopod can't read its helpers' folder, so it can't tell whether this agent still runs, or end it. The agents folder in Octopod's data folder must be yours and private."
    static let untrustedFolderNotice = "Octopod cannot trust this session's helper folder (it cannot be read, or something else owns it), so its agent was left as it is. End the session to stop the agent Octopod recorded for it."

    /// A dead broker of a stored session, and its agent when that still runs.
    struct DeadBroker: Equatable {
        let id: String
        let alive: ProcessIdentity?
    }

    /// What a scan sorted out for the stored sessions.
    struct ScanPlan: Equatable {
        var attach: [String] = []
        var dead: [DeadBroker] = []
        var drain: [BrokerScan] = []
        var unreachable: [String] = []
        /// Stored sessions whose folder is `invalid`: unreachable, with `untrustedFolderNotice`.
        var untrusted: [String] = []
        /// Live brokers whose session is not stored: stopped (step 5).
        var strays: [String] = []
        /// Every stored session a broker entry speaks for: not cold.
        var claimed: Set<String> = []
        /// Sessions known only from the scan, whose brokers may run: housekeeping keeps them.
        var foreign: Set<String> = []
        /// Dead brokers whose session is not stored, with the agent each may have left.
        var foreignDead: [DeadBroker] = []
    }

    /// Start-up (replacing the old recover step). Without brokers, what the old step did:
    /// recorded orphans are reaped, and every stored session is cold.
    func reattachSessions(after cause: RestartCause) async throws {
        await housekeepingRunEnded()
        drive.reattaching = true
        defer { drive.reattaching = false }
        let stored = try store.sessions()
        let report = await runtime.broker?.scan() ?? BrokerScanReport(entries: [], skipped: 0)
        let plan = Self.plan(report, stored: Set(stored.map(\.id)))
        if report.skipped > 0 { log("host: \(report.skipped) broker folders were not looked at") }
        if report.unreadable { log("host: the broker folders could not be looked at; no session's agent is reaped") }
        drive.agentsUnreadable = report.unreadable
        reapOrphans(except: plan.claimed)
        try await recoverSessions(after: cause, keeping: plan.claimed)
        let notice = report.unreadable ? Self.agentsUnreadableNotice : Self.unreachableNotice
        for id in plan.unreachable { await leaveUnreachable(id, notice: notice) }
        for id in plan.untrusted { await leaveUnreachable(id, notice: Self.untrustedFolderNotice) }
        drive.brokerOnly.formUnion(plan.foreign)
        for id in plan.strays { await stopStray(id) }
        for entry in plan.drain { await drain(entry) }
        for dead in plan.dead {
            if let alive = dead.alive, await !reapAgent(of: dead.id, alive) {
                await leaveUnreachable(dead.id, notice: Self.unreachableNotice)
                continue
            }
            if let session = stored.first(where: { $0.id == dead.id }) { await collect(session) }
        }
        // A dead broker's agent is reaped whether or not its session is stored: housekeeping
        // may later delete the folder that names it.
        for dead in plan.foreignDead {
            if let alive = dead.alive, await !reapAgent(of: dead.id, alive) { drive.brokerOnly.insert(dead.id) }
        }
        for session in stored where plan.attach.contains(session.id) { await reattach(session) }
    }

    /// What each entry means for the stored sessions (`stored`, by id). A stored session
    /// whose folder was not judged, or cannot be trusted, is claimed too: nothing is known
    /// of its agent, so it is never reaped by its record (`reapOrphans`).
    static func plan(_ report: BrokerScanReport, stored: Set<String>) -> ScanPlan {
        var plan = ScanPlan()
        // Nothing in `agents` could be judged: any stored session may have a broker there.
        let unjudged = report.unreadable ? stored.sorted() : report.unjudged.filter(stored.contains)
        for id in unjudged where plan.claimed.insert(id).inserted { plan.unreachable.append(id) }
        for entry in report.entries {
            if case .invalid(let folder) = entry, stored.contains(folder), plan.claimed.insert(folder).inserted {
                plan.untrusted.append(folder)
            }
            guard let id = entry.sessionId else { continue }
            guard stored.contains(id) else {
                // A broker without a session is stopped. A dead one's journal is housekeeping's.
                switch entry {
                case .live: plan.strays.append(id)
                case .dead(_, _, _, let alive):
                    plan.foreignDead.append(DeadBroker(id: id, alive: alive))
                    continue
                default: break
                }
                plan.foreign.insert(id)
                continue
            }
            // (Claimed already: not judged, so its entry adds nothing.)
            guard plan.claimed.insert(id).inserted else { continue }
            switch entry {
            case .live: plan.attach.append(id)
            case .dead(_, _, _, let alive): plan.dead.append(DeadBroker(id: id, alive: alive))
            case .incompatible: plan.drain.append(entry)
            default: plan.unreachable.append(id)
            }
        }
        return plan
    }

    /// Attaches to the session's live broker and restores it. A session that cannot be
    /// attached is not started any other way: it shows that it was left as it was.
    func reattach(_ session: SessionInfo) async {
        do throws(AgentFailure) {
            _ = try await ensureRunning(session, use: .attach)
            // The start-up ends with the session settled (its cards are its own again), or
            // after `settleLimit`: one slow restore does not hold every other session back.
            let limit = drive.settleLimit
            let timer = Task {
                try? await Task.sleep(for: limit)
                guard !Task.isCancelled else { return }
                self.stopWaitingForSettle(of: session.id)
            }
            await withCheckedContinuation { settled in
                if drive.gate.suppressesSideEffects(session.id) {
                    drive.settleWaiters[session.id, default: []].append(settled)
                } else {
                    settled.resume()
                }
            }
            timer.cancel()
        } catch {
            log("host: re-attaching session \(session.id) failed (\(error.logWord))")
            if registry.session(session.id) == nil, !drive.unreachable.contains(session.id) {
                await leaveUnreachable(session.id, notice: Self.notReattachedNotice)
            }
        }
    }

    /// The start-up stops waiting for the session's restore; the restore goes on.
    func stopWaitingForSettle(of sessionId: String) {
        guard let waiters = drive.settleWaiters.removeValue(forKey: sessionId) else { return }
        log("host: the restore of session \(sessionId) is not settled yet; the start goes on")
        for waiter in waiters { waiter.resume() }
    }

    // Test hook.
    func useSettleLimit(_ limit: Duration) {
        drive.settleLimit = limit
    }

    /// The session's events are live again (its replay ended, or it is gone): whoever
    /// waits for its restore goes on.
    func endGate(of sessionId: String) {
        drive.gate.end(sessionId)
        for waiter in drive.settleWaiters.removeValue(forKey: sessionId) ?? [] { waiter.resume() }
    }

    // MARK: Dead brokers

    /// Reads the journal of a session whose broker is gone, through the same restore path
    /// as a live one (its events are a replay), and returns when it was read to its end.
    /// The session is then interrupted with a notice, and the folder deleted
    /// (`finishCollect`). The caller has reaped the agent if it still ran.
    ///
    /// One collection per session: a second caller waits for the one under way instead of
    /// reading the journal beside it. A read that did not reach the journal's end (it was
    /// refused, or stopped early) keeps the folder; one that ended without a handshake did
    /// read it all.
    func collect(_ session: SessionInfo) async {
        guard drive.collecting.insert(session.id).inserted else { return await collected(session.id) }
        do throws(AgentFailure) {
            _ = try await spawn(session, use: .attach)
        } catch {
            log("host: reading the journal of session \(session.id) failed (\(error.logWord))")
            await finishCollect(session.id, read: Self.readToItsEnd.contains(error))
            return
        }
        await collected(session.id)
    }

    // Test hook: how many callers wait for the session's collection.
    func collectWaiterCount(_ sessionId: String) -> Int {
        drive.collectWaiters[sessionId]?.count ?? 0
    }

    /// Returns once the session's collection under way has ended, or after `collectLimit`:
    /// an attach whose events never end does not hold its caller for ever. The collection
    /// goes on; a launch is refused until it ends (`spawn`).
    private func collected(_ sessionId: String) async {
        guard drive.collecting.contains(sessionId) else { return }
        let waiter = UUID()
        let (limit, wait) = (drive.collectLimit, drive.collectWait)
        let timer = Task {
            await wait(limit)
            guard !Task.isCancelled else { return }
            self.stopWaitingForCollect(waiter, of: sessionId)
        }
        await withCheckedContinuation { done in
            drive.collectWaiters[sessionId, default: []].append((waiter, done))
        }
        timer.cancel()
    }

    /// A caller stops waiting for the session's collection; the collection goes on.
    private func stopWaitingForCollect(_ waiter: UUID, of sessionId: String) {
        guard var waiting = drive.collectWaiters[sessionId],
              let index = waiting.firstIndex(where: { $0.id == waiter }) else { return }
        let released = waiting.remove(at: index)
        drive.collectWaiters[sessionId] = waiting.isEmpty ? nil : waiting
        log("host: the journal of session \(sessionId) is not read to its end yet; the wait for it stops")
        released.done.resume()
    }

    // Test hook.
    func useCollectLimit(_ limit: Duration, wait: @escaping @Sendable (Duration) async -> Void) {
        drive.collectLimit = limit
        drive.collectWait = wait
    }

    /// A collection ended: the session is interrupted, with a notice, and nothing of it
    /// stays pending. Its folder is deleted only when the journal was `read` to its end.
    /// Otherwise the folder and the journal are kept and the session stays unreachable:
    /// its next start looks at the folder again and collects it then.
    func finishCollect(_ sessionId: String, read: Bool = true) async {
        guard drive.collecting.remove(sessionId) != nil else { return }
        await mergeHistory(of: sessionId)
        registry.remove(sessionId)
        if read { drive.unreachable.remove(sessionId) } else { markUnreachable(sessionId) }
        endGate(of: sessionId)
        drive.replayed[sessionId] = nil
        if let session = try? session(sessionId) {
            expireDecisions(of: session, reason: Self.agentGoneReason)
            _ = setStatus(of: sessionId, to: .interrupted)
        }
        await closeTimeline(of: sessionId, reason: Self.brokerDiedNotice)
        if !read {
            log("host: the journal of session \(sessionId) was not read; its folder is kept for the next look")
        } else if let broker = runtime.broker, !broker.removeFolder(sessionId) {
            drive.brokerOnly.insert(sessionId)
            log("host: the broker folder of session \(sessionId) could not be deleted")
        }
        if read { log("host: collected the journal of session \(sessionId); it is interrupted") }
        for waiter in drive.collectWaiters.removeValue(forKey: sessionId) ?? [] { waiter.done.resume() }
    }
}

extension BrokerScan {
    /// The session the entry is about; nil for a folder that is not one.
    var sessionId: String? {
        switch self {
        case .live(let id, _), .dead(let id, _, _, _), .incompatible(let id, _), .unreachable(let id, _): id
        case .invalid: nil
        }
    }
}

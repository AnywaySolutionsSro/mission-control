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
/// - **Unreachable:** shown, never stopped, reaped or relaunched.
/// - **Broker without a session:** stopped, and its folder deleted.
/// - **Session without a broker:** cold, as after a reboot: a turn that ran is interrupted,
///   and the agent starts on the session's conversation at its first input.
extension HostEngine {
    static let brokerDiedNotice = "The agent's helper process ended while Octopod was away. Send a message or resume the session to continue."
    static let notReattachedNotice = "Octopod could not re-attach to this session's agent. It was left as it is."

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
        let plan = Self.plan(report.entries, stored: Set(stored.map(\.id)))
        if report.skipped > 0 { log("host: \(report.skipped) broker folders were not looked at") }
        reapOrphans(except: plan.claimed)
        try await recoverSessions(after: cause, keeping: plan.claimed)
        for id in plan.unreachable { await leaveUnreachable(id, notice: Self.unreachableNotice) }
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

    /// What each entry means for the stored sessions (`stored`, by id).
    static func plan(_ entries: [BrokerScan], stored: Set<String>) -> ScanPlan {
        var plan = ScanPlan()
        for entry in entries {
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
            plan.claimed.insert(id)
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
    func collect(_ session: SessionInfo) async {
        drive.collecting.insert(session.id)
        do throws(AgentFailure) {
            _ = try await spawn(session, use: .attach)
        } catch {
            log("host: reading the journal of session \(session.id) failed (\(error.logWord))")
            await finishCollect(session.id)
            return
        }
        await withCheckedContinuation { done in
            if drive.collecting.contains(session.id) {
                drive.collectWaiters[session.id, default: []].append(done)
            } else {
                done.resume()
            }
        }
    }

    /// The journal of a dead broker was read to its end: the session is interrupted, with
    /// a notice, nothing of it stays pending, and its folder is deleted.
    func finishCollect(_ sessionId: String) async {
        guard drive.collecting.remove(sessionId) != nil else { return }
        await mergeHistory(of: sessionId)
        registry.remove(sessionId)
        drive.unreachable.remove(sessionId)
        endGate(of: sessionId)
        drive.replayed[sessionId] = nil
        if let session = try? session(sessionId) {
            expireDecisions(of: session, reason: Self.agentGoneReason)
            _ = setStatus(of: sessionId, to: .interrupted)
        }
        await closeTimeline(of: sessionId, reason: Self.brokerDiedNotice)
        if let broker = runtime.broker, !broker.removeFolder(sessionId) {
            drive.brokerOnly.insert(sessionId)
            log("host: the broker folder of session \(sessionId) could not be deleted")
        }
        log("host: collected the journal of session \(sessionId); it is interrupted")
        for waiter in drive.collectWaiters.removeValue(forKey: sessionId) ?? [] { waiter.resume() }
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

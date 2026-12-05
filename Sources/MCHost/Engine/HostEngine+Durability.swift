import Foundation
import MCProtocol

/// Agents that outlive the host (spec §6a): letting go of them on quit, cutting their
/// journals, and what the engine does when a broker is lost, refuses or must go.
///
/// What holds here:
/// - **Quitting stops nothing.** A durable agent is detached; only "End session", the drain
///   of an incompatible broker and a broker without a session stop one.
/// - **Only `exited` proves an exit.** What `stop()` returns is not; a durable transport's
///   `failure()` says whether the agent may still run.
/// - **Never two agents on one conversation.** A session whose broker was lost, refused or
///   cannot be reached is scanned before anything is started for it, and an agent found
///   running is attached (or, when its broker is gone, reaped by verified identity).
extension HostEngine {
    static let brokerLostNotice = "Octopod lost contact with the agent. It checks again before the session continues."
    static let inUseNotice = "This session is in use by another Octopod. It was left as it is."
    static let unreachableNotice = "Octopod cannot reach this session's agent, which may still run. It was left as it is."

    /// What a look at one session's broker found (`recheckBroker`).
    enum Recheck: Equatable {
        /// It runs: attach to it.
        case attach
        /// It is gone and left its journal: read it (`collect`).
        case collect
        /// Nothing is there: the session may start an agent.
        case clear
        /// Something is there that cannot be talked to: start nothing.
        case unreachable
        /// The folder cannot be trusted (`BrokerScan.invalid`): start nothing. Only the
        /// identity the store recorded can find its agent (`reapRecorded`).
        case untrusted
    }

    // MARK: Quitting

    /// The host quits (spec §6.2): every agent is let go of and keeps running under its
    /// broker; a later host attaches and restores. Nothing is started from here on. An
    /// agent that is not under a broker cannot outlive the host and is stopped.
    public func detachSessions() async {
        await shutdownSessions()
    }

    /// Lets go of one driver: a durable one is detached, any other is stopped.
    func release(_ driver: any AgentSession) async {
        if let durable = driver as? any DurableSession {
            await durable.detach()
        } else {
            _ = await driver.stop()
        }
    }

    // MARK: Ends

    /// After `stopAgent`: the stop is proven only when the transport says nothing is
    /// wrong. Otherwise the agent may run on: the session is unreachable, its folder is kept
    /// by housekeeping, and false returns.
    @discardableResult
    func confirmStopped(_ sessionId: String, transport: (any AgentTransport)?) async -> Bool {
        guard let durable = transport as? any DurableTransport, let failure = await durable.failure() else { return true }
        markUnreachable(sessionId)
        log("host: the stop of session \(sessionId) is not proven (\(failure)); its broker is kept and looked at again")
        return false
    }

    /// The events of a session's driver ended. After `exited` its agent is gone. Without it:
    /// a driver the engine let go of (quit, drop) ended as asked; a journal that was read to
    /// its end (`collect`) is finished; any other ended because its broker was lost, so what
    /// the agent does is not known: the session waits for a scan.
    func eventsEnded(of sessionId: String, generation: Int) async {
        // Only the collection's own driver ends it: an older pump's end finishes nothing.
        if drive.collecting.contains(sessionId) {
            guard drive.collectors[sessionId] == generation else { return }
            // Ended by the quit (its driver let go of): not read to its end, so kept.
            return await finishCollect(sessionId, read: !drive.stopping)
        }
        // A stop for a terminal hand-off judges its own end (`stopForTerminal`).
        guard registry.generation(of: sessionId) == generation, handoffs.exitWatch[sessionId] == nil else { return }
        registry.remove(sessionId)
        endGate(of: sessionId)
        drive.unreachable.insert(sessionId)
        if let session = try? session(sessionId) {
            expireDecisions(of: session, reason: Self.agentGoneReason)
            _ = setStatus(of: sessionId, to: .interrupted)
        }
        await closeTimeline(of: sessionId, reason: Self.brokerLostNotice)
        log("host: lost the broker of session \(sessionId); its agent may still run")
        switch await recheckBroker(of: sessionId) {
        case .collect:
            if let session = try? session(sessionId) { await collect(session) }
        case .attach, .clear, .unreachable, .untrusted:
            // Still running, or not known: the next start looks again first (`spawn`).
            break
        }
    }

    /// The agent of a brokered session exited: its broker ends too and leaves its folder,
    /// which is deleted once no process holds it (or the wait runs out, and housekeeping
    /// finds it later). A new broker for the session waits for the deletion.
    func removeFolderWhenFree(of sessionId: String) {
        // A stop that is still being proven, or was not, keeps the folder (`stopAgent`).
        guard let broker = runtime.broker, !drive.proving.contains(sessionId), !drive.unreachable.contains(sessionId) else { return }
        let waiting = drive.folderRemovals[sessionId]
        drive.folderRemovals[sessionId] = Task {
            await waiting?.value
            var waited = Duration.zero
            while broker.isHeld(sessionId), waited < broker.drainLimit {
                await broker.sleep(broker.drainPoll)
                waited += broker.drainPoll
            }
            guard !broker.isHeld(sessionId) else { return }
            _ = broker.removeFolder(sessionId)
        }
    }

    // MARK: The terminal hand-off

    /// Whether the session may have an agent that no driver of this host holds: one that
    /// is unreachable, or one whose broker a scan still finds (a cold session whose broker
    /// was detached by an earlier run, or one that is being drained). A dead broker's agent
    /// that still runs is reaped by identity and its journal collected first.
    func hasBrokeredAgent(_ sessionId: String) async -> Bool {
        guard !drive.unreachable.contains(sessionId) else { return true }
        guard runtime.broker != nil else { return false }
        switch await recheckBroker(of: sessionId) {
        case .clear: return false
        case .collect:
            // Until its collection ended, the journal's driver is still there.
            guard let session = try? session(sessionId) else { return false }
            return await !collect(session)
        case .attach, .unreachable, .untrusted: return true
        }
    }

    /// Returns once the session's broker, whose agent exited, has written its final
    /// journal and let go of its folder (`removeFolderWhenFree`), or the wait ran out.
    func brokerEnded(of sessionId: String) async {
        await drive.folderRemovals[sessionId]?.value
    }

    // MARK: The policy

    /// Keeps the policy a Codex session last reported (nil forgets it), so a restore from a
    /// journal that was cut is handed it back (`AgentLaunchSpec.lastAppliedPolicy`).
    func keepPolicy(_ policy: CodexPolicy?, of sessionId: String) {
        do {
            let text = try policy.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
            try store.setPolicy(text, sessionId: sessionId)
        } catch {
            log("host: storing the policy of session \(sessionId) failed: \(error)")
        }
    }

    /// The policy stored for the session; nil when there is none or it does not read back
    /// (the policy is then not known, which a driver treats as such).
    func storedPolicy(of sessionId: String) -> CodexPolicy? {
        guard let text = try? store.policy(sessionId: sessionId) else { return nil }
        return try? JSONDecoder().decode(CodexPolicy.self, from: Data(text.utf8))
    }

    // MARK: The journal

    /// A turn ended and its events are stored: the driver may cut the journal there (it
    /// refuses while anything is open or not yet taken).
    func checkpointIfAtRest(_ sessionId: String) async {
        guard let durable = registry.session(sessionId) as? any DurableSession else { return }
        _ = await durable.checkpoint()
    }

    /// Looks at one session's broker again (after a loss, or before a start that a loss
    /// held back), and clears `DriveState.unreachable` when nothing runs for the session.
    /// A live broker leaves the session unreachable: only an attach that registers clears
    /// it (`spawn`), so an attach that fails starts nothing else.
    func recheckBroker(of sessionId: String) async -> Recheck {
        // Without brokers nothing can be looked at: an agent that was not seen to exit may
        // still run as the host's own, and the next start's reaper is what finds it.
        guard let broker = runtime.broker else { return .unreachable }
        // This session's folder only: no other broker is probed.
        let entry = await broker.scanSession(sessionId)
        // Any answer but "unreachable" means `agents` can be read again.
        if case .unreachable? = entry {} else { drive.agentsUnreadable = false }
        switch entry {
        case nil:
            return clearUnreachable(sessionId)
        case .invalid?:
            markUnreachable(sessionId)
            return .untrusted
        case .live?:
            return .attach
        case .dead(_, _, _, let alive)?:
            if let alive, await !reapAgent(of: sessionId, alive) {
                markUnreachable(sessionId)
                return .unreachable
            }
            drive.unreachable.remove(sessionId)
            return .collect
        case .incompatible?, .unreachable?:
            markUnreachable(sessionId)
            return .unreachable
        }
    }

    private func clearUnreachable(_ sessionId: String) -> Recheck {
        drive.unreachable.remove(sessionId)
        return .clear
    }

    // Test hooks: a message as a client's send tracks it, and what the engine knows of it.
    func trackMessage(_ clientId: UUID, sessionId: String) {
        compose.inputs.track(clientId, sessionId: sessionId, client: nil)
    }

    func messageState(_ clientId: UUID) -> InputState? {
        compose.inputs[clientId]?.state
    }

    /// Whether nothing may be started for the session until a scan finds its broker again.
    func isUnreachable(_ sessionId: String) -> Bool {
        drive.unreachable.contains(sessionId)
    }

    /// Nothing is started for the session until a scan finds its broker again.
    func markUnreachable(_ sessionId: String) {
        drive.unreachable.insert(sessionId)
        drive.brokerOnly.insert(sessionId)
    }

    /// The session's agent may run where this host cannot reach it: nothing is started for
    /// it, nothing of it stays pending, and it reads as interrupted, with `notice` saying why.
    func leaveUnreachable(_ sessionId: String, notice: String) async {
        markUnreachable(sessionId)
        if let session = try? session(sessionId) {
            expireDecisions(of: session, reason: Self.agentGoneReason)
            _ = setStatus(of: sessionId, to: .interrupted)
        }
        await closeTimeline(of: sessionId, reason: notice)
    }

    // MARK: Starting

    /// How a driver gets its transport: under a broker when the runtime has brokers, else
    /// as a process of the host's own. The engine keeps what was made (`box`).
    func transportMaker(
        for session: SessionInfo, use: BrokerRuntime.Use, box: TransportBox
    ) -> @Sendable (TransportSpec) -> any AgentTransport {
        let (id, agent) = (session.id, session.agent)
        // Without brokers, or without this build's broker program, a launch runs the agent
        // as the host's own process. An attach always goes to the broker.
        guard let broker = runtime.broker, use == .attach || broker.launches else {
            let makeTransport = runtime.makeTransport
            return { box.keep(makeTransport($0)) }
        }
        return { box.keep(broker.transport(id, agent, use, $0)) }
    }

    static func howStarted(_ use: BrokerRuntime.Use, _ conversation: AgentLaunchSpec.Conversation) -> String {
        guard use == .launch else { return "re-attached" }
        return conversation.isNew ? "new conversation" : "resumed"
    }

    // MARK: A start that failed

    /// A start under a broker that failed. Whether an agent runs is then not always known:
    /// - a launch whose broker may have come up (no word in time, a folder or a session
    ///   that is taken): the brokers are scanned, and one found running is attached
    ///   (adopted), never launched a second time;
    /// - another host holds the broker (`busy`): the session says it is in use;
    /// - any other failure of a broker: nothing is started until a scan says otherwise.
    func startFailed(
        _ error: AgentFailure, session: SessionInfo, use: BrokerRuntime.Use, transport: (any AgentTransport)?
    ) async throws(AgentFailure) -> any AgentSession {
        guard let durable = transport as? any DurableTransport, let failure = await durable.failure() else { throw error }
        log("host: the broker of session \(session.id) failed (\(failure))")
        switch failure {
        case .launch(.invalidArguments), .launch(.secretInArguments), .launch(.notInstalled):
            throw error
        case .launch:
            switch await recheckBroker(of: session.id) {
            case .attach: return try await spawn(session, use: .attach)
            case .collect: await collect(session)
            case .unreachable: await leaveUnreachable(session.id, notice: Self.unreachableNotice)
            case .untrusted: await leaveUnreachable(session.id, notice: Self.untrustedFolderNotice)
            case .clear: break
            }
            throw error
        case .busy:
            await leaveUnreachable(session.id, notice: Self.inUseNotice)
            throw error
        default:
            await leaveUnreachable(session.id, notice: Self.unreachableNotice)
            throw error
        }
    }
}

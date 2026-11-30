import Foundation
import MCProtocol

/// The terminal hand-off (spec §6.9): opening a session's conversation in its agent's own
/// TUI, and returning from it.
///
/// A session is driven by its structured agent or by a terminal, never both. The engine
/// proves each side is gone before it starts the other:
///
/// - **Open:** the session's agent is stopped, and the window starts only after the
///   agent's `exited` was handled and its broker, if it has one, reported no failure. What
///   `stop()` returns is not used as proof.
/// - **Return:** the window is killed, and the session is driven again only after tmux
///   reports the window gone and the processes it ran are gone (`TerminalHandoff.close`).
/// - **In between:** `refuseWhileInTerminal` keeps `spawn` from starting an agent while a
///   hand-off is under way or the stored drive is `terminal`. Starting an agent never asks
///   tmux; only the hand-off needs it, and only the hand-off fails when tmux cannot run.
extension HostEngine {
    static let openCommand = "open in terminal"
    static let returnCommand = "return from terminal"
    static let tidyCommand = "closing a stray terminal window"
    /// What a handler that types into, or reads, a session's own tmux pane answers for a
    /// session that is open in a terminal: that window is the user's.
    static let inTerminalReason = "this conversation is open in a terminal"
    static let openedInTerminalNotice = "The turn was interrupted to open the conversation in a terminal."
    /// Session ids on the wire are bounded before anything is looked up or hashed.
    static let maxSessionIdBytes = 128

    /// The refusal as the client reads it. The connection names the request it answers
    /// (`ServerMessage.answering`), so a client ends only the matching wait.
    static func handoffError(_ refusal: HandoffRefusal) -> ServerMessage {
        .error(refusal.reason)
    }

    /// The invariant's one place. Built for each use from the engine's current paths; it
    /// holds no state.
    var handoff: TerminalHandoff {
        let (claude, codex) = (config.claudePath, config.codexPath)
        return TerminalHandoff(tmux: tmux, claude: { claude }, codex: { codex }, probe: orphanProbe)
    }

    // MARK: Messages

    /// `ClientMessage.openInTerminal`. From a laptop it needs a presence proof for exactly
    /// this session and this `interrupt` (`PresenceStatement.openInTerminal`). A session
    /// that is already in a terminal, or on its way there, answers nothing more: the
    /// `sessionUpdated` of the open under way is the answer.
    func openInTerminal(
        _ sessionId: String, interrupt: Bool, proof: PresenceProof?, client: ClientOutbox?
    ) async -> [ServerMessage] {
        guard Self.isBoundedSessionId(sessionId) else {
            return [Self.handoffError(.unknownSession)]
        }
        let statement = PresenceStatement.openInTerminal(sessionId: sessionId, interrupt: interrupt)
        if let refusal = presence.check(proof, for: statement, from: client?.presence ?? .local, now: clock()) {
            log("host: refused to open a session in a terminal for a remote client: \(refusal)")
            return [.error(refusal.message)]
        }
        // A second TUI beside an old terminal that may run the conversation: never.
        if let held = conflictRefusal(sessionId) { return held }
        return await handOff(sessionId, as: .open, command: Self.openCommand) { session throws(HandoffRefusal) in
            try await self.open(session, interrupt: interrupt)
        }
    }

    /// `ClientMessage.returnFromTerminal`. A session that is not in a terminal answers
    /// nothing: it is where the client wants it.
    ///
    /// The return ends whatever agent runs in the terminal. From a laptop it therefore
    /// needs a presence proof for `PresenceStatement.returnFromTerminal` while that agent
    /// runs (`terminalAgentRuns`). A request without one is answered with the coded
    /// refusal `presenceRequired` and changes nothing: the client asks the person and sends
    /// it again. Once the agent has exited no proof is asked, so no prompt shows.
    func returnFromTerminal(_ sessionId: String, proof: PresenceProof?, client: ClientOutbox?) async -> [ServerMessage] {
        guard Self.isBoundedSessionId(sessionId) else {
            return [Self.handoffError(.unknownSession)]
        }
        let connection = client?.presence ?? .local
        let found: SessionInfo?
        do {
            found = try session(sessionId)
        } catch {
            // Whether a live terminal would be closed is not known: a laptop is refused.
            guard connection == .local else { return [Self.handoffError(.store)] }
            found = nil
        }
        if connection != .local, let session = found, session.drive == .terminal, await terminalAgentRuns(session) {
            let statement = PresenceStatement.returnFromTerminal(sessionId: sessionId)
            if let refusal = presence.check(proof, for: statement, from: connection, now: clock()) {
                log("host: refused to close a live terminal for a remote client: \(refusal)")
                guard refusal == .missing else { return [.error(refusal.message)] }
                return [.failure(HostError(.presenceRequired, message: refusal.message))]
            }
        }
        return await handOff(sessionId, as: .comeBack, command: Self.returnCommand) { session throws(HandoffRefusal) in
            try await self.comeBack(session)
        }
    }

    static func isBoundedSessionId(_ id: String) -> Bool {
        (1...maxSessionIdBytes).contains(id.utf8.count)
    }

    /// Runs one flight of the session, alone: the session is read now, and from here to the
    /// end of `body` it has the flight, so nothing else starts an agent or a window for it.
    /// A request for where the session already is, or is already going, is a repeat and
    /// changes nothing. Anything else during a flight is refused as busy, and so is every
    /// request during the tick's tidy: an open is never taken for a repeat of it.
    private func handOff(
        _ sessionId: String, as flight: HandoffState.Flight, command: String,
        _ body: (SessionInfo) async throws(HandoffRefusal) -> Void
    ) async -> [ServerMessage] {
        // A launch that is under way finishes first. A flight never begins beside one: the
        // launch would be refused half-way and its agent stopped with nobody watching its
        // exit. From the session's read below to the flight there is no suspension.
        while handoffs.flights[sessionId] == nil, let underway = drive.starting[sessionId] {
            log("host: \(command) of session \(sessionId) waits for its agent to finish starting")
            _ = await underway.value
        }
        let found: SessionInfo?
        do {
            found = try session(sessionId)
        } catch {
            return [Self.handoffError(.store)]
        }
        guard let session = found else { return [Self.handoffError(.unknownSession)] }
        // Being ended: nothing is opened or returned for it any more.
        guard !drive.ending.contains(sessionId) else { return [Self.handoffError(.ended)] }
        if let underway = handoffs.flights[sessionId] {
            return underway == flight && flight != .tidy ? [] : [Self.handoffError(.busy)]
        }
        guard session.drive != flight.target else { return [] }
        handoffs.flights[sessionId] = flight
        defer { handoffs.flights[sessionId] = nil }
        do throws(HandoffRefusal) {
            try await body(session)
            return []
        } catch {
            log("host: \(command) failed for session \(sessionId): \(error.reason)")
            return [Self.handoffError(error)]
        }
    }

    /// Whether the agent in the session's terminal still runs. With the processes the
    /// window ran when it opened, they answer, by pid and start time: kept in the store, a
    /// host that restarted knows them too. Without them (they could not be read), a window
    /// that is there runs its agent. A tmux that cannot say counts as running.
    private func terminalAgentRuns(_ session: SessionInfo) async -> Bool {
        let handoff = handoff
        guard let hasWindow = try? await handoff.hasWindow(session) else { return true }
        // A store that cannot say what the window ran counts as running.
        guard let known = terminalProcesses(of: session.id) else { return true }
        if !known.isEmpty { return handoff.isRunning(known) }
        return hasWindow
    }

    /// The processes the session's terminal window ran when it opened: from memory, or from
    /// the store after a restart. Empty when neither knows them; nil when the store cannot be
    /// read, which the callers take as "its agent may run".
    func terminalProcesses(of sessionId: String) -> [ProcessIdentity]? {
        if let known = handoffs.processes[sessionId] { return known }
        do {
            let stored = try store.terminalProcesses(sessionId: sessionId)
            if !stored.isEmpty { handoffs.processes[sessionId] = stored }
            return stored
        } catch {
            log("host: reading the terminal processes of session \(sessionId) failed: \(error)")
            return nil
        }
    }

    /// Keeps the processes of the session's terminal, in memory and in the store; none
    /// forgets them. One the store does not take is still kept in memory, and logged.
    private func keepTerminalProcesses(_ processes: [ProcessIdentity], of sessionId: String) {
        handoffs.processes[sessionId] = processes.isEmpty ? nil : processes
        do {
            try store.saveTerminalProcesses(processes, sessionId: sessionId)
        } catch {
            log("host: storing the terminal processes of session \(sessionId) failed: \(error)")
        }
    }

    // MARK: Open

    /// Everything that can refuse is asked before the agent is stopped: the turn, the
    /// conversation, the agent's executable, the folder and tmux. Then the agent is stopped
    /// and seen to exit, and only then the window starts and the session's drive changes.
    private func open(_ session: SessionInfo, interrupt: Bool) async throws(HandoffRefusal) {
        _ = try turnRuns(in: session.id, interrupt: interrupt)
        let conversation = try handoffConversation(of: session)
        let handoff = handoff
        let spec: AgentLaunchSpec
        do throws(AgentFailure) {
            spec = try await launchSpec(for: session, conversation: .resume(id: conversation))
        } catch {
            throw .launch
        }
        do throws(HandoffFailure) {
            _ = try await handoff.command(for: session, conversationId: conversation)
            guard try await !handoff.hasWindow(session) else { throw .alreadyOpen }
        } catch {
            throw HandoffRefusal(error)
        }
        // The checks above waited. A turn may have begun since, and the conversation may be
        // another: both are read again right before the stop.
        let working = try turnRuns(in: session.id, interrupt: interrupt)
        guard try handoffConversation(of: session) == conversation else { throw .noConversation }
        guard await stopForTerminal(session) else { throw .notStopped }
        // The host stopped the agent, so the host says what the session is now: its turn,
        // if it had one, is over, whether or not the window then opens.
        if working { await closeTimeline(of: session.id, reason: Self.openedInTerminalNotice) }
        _ = setStatus(of: session.id, to: .idle)
        // The waits above let other work in: the session may have been ended, or the host quit.
        guard isKnown(session.id), !drive.stopping else { throw .ended }
        // The store says "terminal" before the window exists: from here no agent is started
        // for the session, whatever happens to the host, and nobody has to ask tmux to know.
        try storeDrive(.terminal, of: session.id)
        do throws(HandoffFailure) {
            try await handoff.open(
                session, conversationId: conversation, cwd: spec.workingDirectory,
                env: Self.terminalEnvironment(spec.environment, for: session.agent),
                isDriven: registry.session(session.id) != nil || drive.starting[session.id] != nil)
        } catch {
            await abandonOpen(of: session, processes: [])
            throw HandoffRefusal(error)
        }
        let processes = await handoff.processes(of: session)
        do throws(HandoffRefusal) {
            try moved(session.id, to: .terminal)
        } catch {
            await abandonOpen(of: session, processes: processes)
            throw error
        }
        keepTerminalProcesses(processes, of: session.id)
        log("host: session \(session.id) is open in a terminal")
    }

    /// Whether a turn runs in the session, as the store says now. A running turn needs the
    /// user's `interrupt`.
    private func turnRuns(in sessionId: String, interrupt: Bool) throws(HandoffRefusal) -> Bool {
        let current: SessionInfo?
        do {
            current = try session(sessionId)
        } catch {
            throw .store
        }
        guard let current else { throw .ended }
        let working = current.status == .working || current.status == .waitingOnMe
        guard !working || interrupt else { throw .working }
        return working
    }

    /// What a terminal window gets on purpose from an agent's scrubbed environment: the
    /// login shell's `PATH` and, for Claude, `CLAUDE_CONFIG_DIR`, so the terminal reads the
    /// same Claude files as the session did. Nothing else, and never an API key.
    static func terminalEnvironment(_ scrubbed: [String: String], for agent: AgentKind) -> [String: String] {
        let kept: Set<String> = agent == .claude ? ["PATH", "CLAUDE_CONFIG_DIR"] : ["PATH"]
        return scrubbed.filter { kept.contains($0.key) }
    }

    /// An open that did not happen. The session is Octopod's to drive again only once its
    /// window is seen to be gone (it is closed here, with what it ran). A window that may
    /// still be there keeps the session marked as in a terminal: nothing is started beside
    /// it, and the reconcile tick returns the session when the window is gone.
    private func abandonOpen(of session: SessionInfo, processes: [ProcessIdentity]) async {
        do throws(HandoffFailure) {
            try await handoff.close(session, processes: processes)
        } catch {
            log("host: the terminal window of session \(session.id) may still be there; the session stays in a terminal")
            return
        }
        restoreDrive(of: session.id)
    }

    private func storeDrive(_ target: SessionDrive, of sessionId: String) throws(HandoffRefusal) {
        do {
            try store.setDrive(target, sessionId: sessionId)
        } catch {
            throw .store
        }
    }

    /// The open did not happen: the session is Octopod's to drive again. If the store
    /// cannot take that, the session reads as in a terminal that has no window, and the
    /// reconcile tick returns it.
    private func restoreDrive(of sessionId: String) {
        do throws(HandoffRefusal) {
            try storeDrive(.structured, of: sessionId)
        } catch {
            log("host: session \(sessionId) stays marked as in a terminal until the next tick: \(error.reason)")
        }
    }

    /// The conversation a terminal resumes: the one stored for the session, which only it
    /// may hold. A session whose agent has had no turn has none.
    private func handoffConversation(of session: SessionInfo) throws(HandoffRefusal) -> String {
        let stored: String?
        let owner: String?
        do {
            stored = try store.launch(sessionId: session.id)?.conversationId
            owner = try stored.flatMap { try store.session(conversationId: $0) }
        } catch {
            throw .store
        }
        guard let stored, Self.isConversationId(stored), owner == session.id else { throw .noConversation }
        return stored
    }

    /// Stops the session's agent and returns true only when it is known to be gone: it had
    /// none, or the `exited` of that very launch was handled (`noteExitHandled`, a positive
    /// record by the launch's generation) and neither its transport nor its driver reports
    /// a broker failure. The agent is stopped, never let go of (`DurableSession.detach`
    /// would leave it running under its broker), and what `stop()` returns is not proof of
    /// an exit. Nor is the driver's absence from the registry: others take drivers out too.
    ///
    /// An agent whose events ended without `exited`, or whose broker was lost, may still
    /// run: the session is marked unreachable, as when contact is lost, and false returns.
    func stopForTerminal(_ session: SessionInfo) async -> Bool {
        // A journal being read is read to its end first; its driver is never stopped.
        guard await collected(session.id) else { return false }
        // An agent that was stopped or let go of is gone once its pump has ended.
        if let draining = drive.draining[session.id] { await draining.value }
        guard let driver = registry.session(session.id), let pump = registry.pump(session.id),
              let generation = registry.generation(of: session.id)
        else { return await !hasBrokeredAgent(session.id) }
        handoffs.exitWatch[session.id] = (generation, false)
        defer { handoffs.exitWatch[session.id] = nil }
        let transport = registry.transport(session.id)
        _ = await driver.stop()
        await pump.value
        // `lostContact` already said why.
        guard !drive.unreachable.contains(session.id) else { return false }
        let exitHandled = handoffs.exitWatch[session.id]?.seen == true
        // Stricter than an ordinary exit: even a gone broker's journal that recorded the exit
        // (`lostContact`) opens no window. Only a live broker's word counts here.
        let driverFailed = await (driver as? any DurableSession)?.brokerFailure() != nil
        let brokerFailed = driverFailed ? true : await (transport as? any DurableTransport)?.failure() != nil
        if exitHandled, !brokerFailed {
            // The broker ends after its agent: its final journal is written before the window.
            await brokerEnded(of: session.id)
            return true
        }
        if registry.generation(of: session.id) == generation { registry.remove(session.id) }
        drive.unreachable.insert(session.id)
        expireDecisions(of: session, reason: Self.agentGoneReason)
        await closeTimeline(of: session.id, reason: Self.lostContactNotice)
        _ = setStatus(of: session.id, to: .interrupted)
        log("host: the agent of session \(session.id) was not seen to exit; it may still run")
        return false
    }

    /// How long a stopped driver that has no pump is given to emit its `exited`.
    static let exitDrainLimit: Duration = .seconds(5)

    /// Stops a driver that was started and never registered (a launch that failed after
    /// `start()`), and returns true only when it is known to be gone: its own `exited` was
    /// read (`exited` when the caller read it already, else from its events here, for at
    /// most `limit`) and, for a `DurableSession`, `brokerFailure()` is nil. What `stop()`
    /// returns is not proof: a broker's stop can return while the agent still runs.
    func stopUnregistered(
        _ driver: any AgentSession, exited: Bool, within limit: Duration = HostEngine.exitDrainLimit
    ) async -> Bool {
        _ = await driver.stop()
        var seen = exited
        if !seen {
            let events = driver.events
            let drain = Task {
                for await event in events {
                    if case .exited = event { return true }
                }
                return false
            }
            let timer = Task {
                try? await Task.sleep(for: limit)
                drain.cancel()
            }
            seen = await drain.value
            timer.cancel()
        }
        let brokerFailed = await (driver as? any DurableSession)?.brokerFailure() != nil
        return seen && !brokerFailed
    }

    /// Called where an agent's `exited` is handled (`agentExited`): the record an open in a
    /// terminal waits for. Only the exit of the launch it is stopping counts.
    func noteExitHandled(of sessionId: String, generation: Int?) {
        guard let watch = handoffs.exitWatch[sessionId], watch.generation == generation else { return }
        handoffs.exitWatch[sessionId] = (watch.generation, true)
    }

    // MARK: Return

    /// Closes the terminal and gives the session back to its structured agent, which
    /// starts on the next input and seeds the conversation again from the agent's history:
    /// what was said in the terminal is not in the timeline the engine fed.
    private func comeBack(_ session: SessionInfo) async throws(HandoffRefusal) {
        // Not knowing what the window ran, nothing is given back: the store answers later.
        guard let known = terminalProcesses(of: session.id) else { throw .store }
        do throws(HandoffFailure) {
            try await handoff.close(session, processes: known)
        } catch {
            throw HandoffRefusal(error)
        }
        keepTerminalProcesses([], of: session.id)
        // What was said in the terminal is not in the timeline: it is read again, from the
        // agent's files when the conversation is next watched (`seedColdHistory`) and from
        // the agent when it next starts (`seedHistory`).
        drive.driven.remove(session.id)
        drive.seeded.remove(session.id)
        drive.looked.remove(session.id)
        // Ended while the window closed: there is nothing left to give back.
        guard isKnown(session.id) else { return }
        try moved(session.id, to: .structured)
        log("host: session \(session.id) returned from its terminal")
    }

    /// Stores and announces the session's new drive. It is idle either way: the terminal's
    /// turns are not the engine's to follow, and a returned session waits for input.
    private func moved(_ sessionId: String, to target: SessionDrive) throws(HandoffRefusal) {
        do {
            guard let current = try session(sessionId) else { throw HandoffRefusal.ended }
            let updated = current.with(drive: target).with(status: .idle, lastActivity: clock())
            try store.upsert(updated)
            announce(updated)
        } catch let refusal as HandoffRefusal {
            throw refusal
        } catch {
            throw .store
        }
    }

    // MARK: The invariant, from the agent's side

    /// Called before an agent is started (`spawn`): refused while a hand-off of the session
    /// is under way, and while the store says the session is in a terminal, read now and
    /// not from what the caller holds. tmux is not asked: starting an agent never depends
    /// on it. An open stores `terminal` before its window exists, and a return stores
    /// `structured` only after the window and its processes are gone, so the stored drive
    /// covers every moment a terminal may run. A store that cannot answer refuses.
    func refuseWhileInTerminal(_ session: SessionInfo) throws(AgentFailure) {
        guard handoffs.flights[session.id] == nil else { throw .refused(Self.inTerminalCode) }
        let stored: SessionInfo?
        do {
            stored = try self.session(session.id)
        } catch {
            throw .refused(Self.storeCode)
        }
        guard stored?.drive != .terminal else { throw .refused(Self.inTerminalCode) }
    }

    // MARK: The reconcile tick

    /// What the reconcile tick does about terminals (`reconcileSessions`); `live` is tmux's
    /// list as the tick read it.
    ///
    /// - A session in a terminal whose window is gone (its agent was quit there) returns,
    ///   exactly as "Return" does.
    /// - A session driven by Octopod that has a window gets it closed (`settleStray`).
    ///
    /// Each goes through `handOff`, which reads the session again and asks tmux again, so
    /// a hand-off that began since the tick's list is never undone by it.
    func reconcileTerminals(live: Set<String>) async {
        let sessions: [SessionInfo]
        do {
            sessions = try store.sessions()
        } catch {
            log("host: reconciling terminals failed: \(error)")
            return
        }
        let known = Set(sessions.map(\.id))
        handoffs.processes = handoffs.processes.filter { known.contains($0.key) }
        for session in sessions {
            if session.drive == .terminal, !live.contains(session.name) {
                _ = await handOff(session.id, as: .comeBack, command: Self.returnCommand) { current throws(HandoffRefusal) in
                    guard await !self.handoff.isOpen(current) else { return }
                    try await self.comeBack(current)
                }
            } else if session.drive == .structured, live.contains(session.name), !isLingering(session.name) {
                // A listed TUI from before the update that shares the name is the user's to end.
                _ = await handOff(session.id, as: .tidy, command: Self.tidyCommand) { current throws(HandoffRefusal) in
                    try await self.settleStray(current)
                }
            }
        }
    }

    /// A window for a session the store says Octopod drives. No hand-off leaves one: an
    /// open stores `terminal` before it starts its window. So the window is not the
    /// session's terminal, and it is closed before it can be a second driver.
    private func settleStray(_ session: SessionInfo) async throws(HandoffRefusal) {
        let handoff = handoff
        do throws(HandoffFailure) {
            guard try await handoff.hasWindow(session) else { return }
            try await handoff.close(session)
            log("host: closed a terminal window of session \(session.id), which Octopod drives")
        } catch {
            throw HandoffRefusal(error)
        }
    }

    // MARK: - Test hooks

    var handoffFlights: [String: HandoffState.Flight] { handoffs.flights }
    var handoffProcesses: [String: [ProcessIdentity]] { handoffs.processes }

    /// Forgets what memory holds of the session's terminal, as a restart does.
    func forgetTerminalProcessesForTests(_ sessionId: String) {
        handoffs.processes[sessionId] = nil
    }
    var handoffExitWatch: [String: (generation: Int, seen: Bool)] { handoffs.exitWatch }

    /// Nothing of the session's conversation is marked as read: the next watch and the next
    /// launch seed its timeline again.
    func timelineWillBeSeededAgain(_ sessionId: String) -> Bool {
        !drive.driven.contains(sessionId) && !drive.seeded.contains(sessionId) && !drive.looked.contains(sessionId)
    }

    func watchExit(of sessionId: String, generation: Int) {
        handoffs.exitWatch[sessionId] = (generation, false)
    }
}

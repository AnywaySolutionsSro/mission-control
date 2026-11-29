import Foundation
import MCProtocol

/// What the engine keeps about terminal hand-offs. Nothing here says whether a session is
/// in a terminal: the store's `drive` and tmux do.
struct HandoffState {
    /// Hand-offs under way, by session, with the drive each is moving to. While a session
    /// has one, no agent is started for it and no second hand-off begins.
    var flights: [String: SessionDrive] = [:]
    /// The processes each terminal window ran when it opened (`TerminalHandoff.processes`).
    /// In memory only: after a restart they are read from the window when it closes.
    var processes: [String: [ProcessIdentity]] = [:]
}

/// Why the engine did not hand a session over, as the user is told.
struct HandoffRefusal: Error, Equatable {
    let reason: String

    static let working = HandoffRefusal(reason: "the session is working")
    static let busy = HandoffRefusal(reason: "another hand-off of this session is under way")
    static let unknownSession = HandoffRefusal(reason: HostErrorText.unknownSession)
    static let store = HandoffRefusal(reason: HostErrorText.storeFailure)
    static let launch = HandoffRefusal(reason: "the session's launch record could not be read")
    static let notDriven = HandoffRefusal(reason: "this session is not driven by Octopod")
    static let noConversation = HandoffRefusal(reason: "the session has no conversation yet; send a message first")
    static let agentMissing = HandoffRefusal(reason: "the agent is not installed")
    static let stillDriven = HandoffRefusal(reason: "the agent is still running")
    static let notStopped = HandoffRefusal(reason: "the agent was not seen to stop")
    static let alreadyOpen = HandoffRefusal(reason: "a terminal is already open for this session")
    static let ended = HandoffRefusal(reason: "the session ended")
    static let terminal = HandoffRefusal(reason: "the terminal did not answer")
    static let stillRunning = HandoffRefusal(reason: "the terminal's agent is still running")

    /// Fixed words for each failure; tmux's own text is never shown.
    init(_ failure: HandoffFailure) {
        self = switch failure {
        case .stillDriven: .stillDriven
        case .alreadyOpen: .alreadyOpen
        case .noConversation: .noConversation
        case .agentMissing: .agentMissing
        case .tmux(TerminalHandoff.stillRunningCode): .stillRunning
        case .tmux: .terminal
        }
    }

    init(reason: String) {
        self.reason = reason
    }
}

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
///   hand-off is under way or tmux has the session's window.
extension HostEngine {
    static let openCommand = "open in terminal"
    static let returnCommand = "return from terminal"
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
        return await handOff(sessionId, to: .terminal, command: Self.openCommand) { session throws(HandoffRefusal) in
            try await self.open(session, interrupt: interrupt)
        }
    }

    /// `ClientMessage.returnFromTerminal`. A session that is not in a terminal answers
    /// nothing: it is where the client wants it.
    func returnFromTerminal(_ sessionId: String) async -> [ServerMessage] {
        guard Self.isBoundedSessionId(sessionId) else {
            return [Self.handoffError(.unknownSession)]
        }
        return await handOff(sessionId, to: .structured, command: Self.returnCommand) { session throws(HandoffRefusal) in
            try await self.comeBack(session)
        }
    }

    static func isBoundedSessionId(_ id: String) -> Bool {
        (1...maxSessionIdBytes).contains(id.utf8.count)
    }

    /// Runs one hand-off of the session towards `target`, alone: the session is read now,
    /// and from here to the end of `body` it has a flight, so nothing else starts an agent
    /// or a window for it. A request for where the session already is, or is going, is a
    /// repeat and changes nothing.
    private func handOff(
        _ sessionId: String, to target: SessionDrive, command: String,
        _ body: (SessionInfo) async throws(HandoffRefusal) -> Void
    ) async -> [ServerMessage] {
        let found: SessionInfo?
        do {
            found = try session(sessionId)
        } catch {
            return [Self.handoffError(.store)]
        }
        guard let session = found else { return [Self.handoffError(.unknownSession)] }
        if let flight = handoffs.flights[sessionId] {
            return flight == target ? [] : [Self.handoffError(.busy)]
        }
        guard session.drive != target else { return [] }
        guard session.drive != nil else { return [Self.handoffError(.notDriven)] }
        handoffs.flights[sessionId] = target
        defer { handoffs.flights[sessionId] = nil }
        do throws(HandoffRefusal) {
            try await body(session)
            return []
        } catch {
            log("host: \(command) failed for session \(sessionId): \(error.reason)")
            return [Self.handoffError(error)]
        }
    }

    // MARK: Open

    /// Everything that can refuse is asked before the agent is stopped: the turn, the
    /// conversation, the agent's executable, the folder and tmux. Then the agent is stopped
    /// and seen to exit, and only then the window starts and the session's drive changes.
    private func open(_ session: SessionInfo, interrupt: Bool) async throws(HandoffRefusal) {
        let working = session.status == .working || session.status == .waitingOnMe
        guard !working || interrupt else { throw .working }
        let conversation = try handoffConversation(of: session)
        let handoff = handoff
        do throws(HandoffFailure) {
            _ = try await handoff.command(for: session, conversationId: conversation)
            guard try await !handoff.hasWindow(session) else { throw .alreadyOpen }
        } catch {
            throw HandoffRefusal(error)
        }
        let spec: AgentLaunchSpec
        do throws(AgentFailure) {
            spec = try await launchSpec(for: session, conversation: .resume(id: conversation))
        } catch {
            throw .launch
        }
        guard await stopForTerminal(session) else { throw .notStopped }
        // The host stopped the agent, so the host says what the session is now: its turn,
        // if it had one, is over, whether or not the window then opens.
        if working { await closeTimeline(of: session.id, reason: Self.openedInTerminalNotice) }
        _ = setStatus(of: session.id, to: .idle)
        // The waits above let other work in: the session may have been ended, or the host quit.
        guard isKnown(session.id), !drive.stopping else { throw .ended }
        do throws(HandoffFailure) {
            try await handoff.open(
                session, conversationId: conversation, cwd: spec.workingDirectory,
                env: spec.environment.filter { $0.key == "PATH" },
                isDriven: registry.session(session.id) != nil || drive.starting[session.id] != nil)
        } catch {
            throw HandoffRefusal(error)
        }
        let processes = await handoff.processes(of: session)
        do throws(HandoffRefusal) {
            try moved(session.id, to: .terminal)
        } catch {
            // The session is not the terminal's: its window does not stay.
            _ = try? await handoff.close(session, processes: processes)
            throw error
        }
        handoffs.processes[session.id] = processes
        log("host: session \(session.id) is open in a terminal")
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
    /// none, or its `exited` was handled (which is what takes it out of the registry) and
    /// neither its transport nor its driver reports a broker failure. The agent is stopped,
    /// never let go of (`DurableSession.detach` would leave it running under its broker),
    /// and what `stop()` returns is not proof of an exit.
    ///
    /// An agent whose events ended without `exited`, or whose broker was lost, may still
    /// run: the session is marked unreachable, as when contact is lost, and false returns.
    private func stopForTerminal(_ session: SessionInfo) async -> Bool {
        if let underway = drive.starting[session.id] { _ = await underway.value }
        // An agent the engine let go of from its own pump is gone once that pump ended.
        if let draining = drive.draining.removeValue(forKey: session.id) { await draining.value }
        guard let driver = registry.session(session.id), let pump = registry.pump(session.id) else {
            return !drive.unreachable.contains(session.id)
        }
        _ = await driver.stop()
        await pump.value
        // `lostContact` already said why.
        guard !drive.unreachable.contains(session.id) else { return false }
        let brokerFailed = await (driver as? any DurableSession)?.brokerFailure() != nil
        guard registry.session(session.id) != nil || brokerFailed else { return true }
        registry.remove(session.id)
        drive.unreachable.insert(session.id)
        expireDecisions(of: session, reason: Self.agentGoneReason)
        await closeTimeline(of: session.id, reason: Self.lostContactNotice)
        _ = setStatus(of: session.id, to: .interrupted)
        log("host: the agent of session \(session.id) was not seen to exit; it may still run")
        return false
    }

    // MARK: Return

    /// Closes the terminal and gives the session back to its structured agent, which
    /// starts on the next input and seeds the conversation again from the agent's history:
    /// what was said in the terminal is not in the timeline the engine fed.
    private func comeBack(_ session: SessionInfo) async throws(HandoffRefusal) {
        do throws(HandoffFailure) {
            try await handoff.close(session, processes: handoffs.processes[session.id, default: []])
        } catch {
            throw HandoffRefusal(error)
        }
        handoffs.processes[session.id] = nil
        drive.driven.remove(session.id)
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
    /// is under way, and while tmux has the session's window or cannot say.
    func refuseWhileInTerminal(_ session: SessionInfo) async throws(AgentFailure) {
        guard handoffs.flights[session.id] == nil, await !handoff.isOpen(session) else {
            throw .refused(Self.inTerminalCode)
        }
    }

    // MARK: The reconcile tick

    /// What the reconcile tick does about terminals (`reconcileSessions`); `live` is tmux's
    /// list as the tick read it.
    ///
    /// - A session in a terminal whose window is gone (its agent was quit there) returns,
    ///   exactly as "Return" does.
    /// - A session driven by Octopod that has a window is settled (`settleStray`).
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
                _ = await handOff(session.id, to: .structured, command: Self.returnCommand) { current throws(HandoffRefusal) in
                    guard await !self.handoff.isOpen(current) else { return }
                    try await self.comeBack(current)
                }
            } else if session.drive == .structured, live.contains(session.name) {
                _ = await handOff(session.id, to: .terminal, command: Self.openCommand) { current throws(HandoffRefusal) in
                    try await self.settleStray(current)
                }
            }
        }
    }

    /// A window for a session the store says Octopod drives: a host that died between
    /// starting the window and storing the drive leaves one. With no agent of the session
    /// live, the terminal has the conversation, and the session's drive says so from now
    /// on. With a live agent, the window is the second driver, and it is closed.
    private func settleStray(_ session: SessionInfo) async throws(HandoffRefusal) {
        let handoff = handoff
        do throws(HandoffFailure) {
            guard try await handoff.hasWindow(session) else { return }
            if registry.session(session.id) != nil || drive.starting[session.id] != nil {
                try await handoff.close(session)
                log("host: closed a terminal window of session \(session.id), which Octopod drives")
                return
            }
        } catch {
            throw HandoffRefusal(error)
        }
        let processes = await handoff.processes(of: session)
        try moved(session.id, to: .terminal)
        handoffs.processes[session.id] = processes
        log("host: session \(session.id) has a terminal window and no agent; it is in a terminal now")
    }

    // MARK: - Test hooks

    var handoffFlights: [String: SessionDrive] { handoffs.flights }
    var handoffProcesses: [String: [ProcessIdentity]] { handoffs.processes }
}

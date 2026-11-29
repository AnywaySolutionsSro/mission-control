import Foundation
import MCProtocol

/// What the engine keeps per driven session besides its driver. Everything here is
/// forgotten with the session (`forgetDrive`).
struct DriveState {
    typealias Launch = Task<Result<any AgentSession, AgentFailure>, Never>

    /// Launches under way: a second caller waits for the same one, so a session is never
    /// spawned twice.
    var starting: [String: Launch] = [:]
    /// Each session's live conversation. Kept for as long as the session, not its process,
    /// so its notice ids go on counting across the session's processes.
    var timelines: [String: LiveTimeline] = [:]
    /// The flush of streamed text that is due next, per session.
    var flushes: [String: Task<Void, Never>] = [:]
    /// Sessions this run has driven: their timeline is what the engine fed it.
    var driven: Set<String> = []
    /// The pump of an agent the engine let go of from inside that pump (`dropAgent`): the
    /// session gets no new agent until the old one's last event was handled.
    var draining: [String: Task<Void, Never>] = [:]
    var restrictions: [String: SessionRestriction] = [:]
    /// Sessions whose broker was lost: what their agent does is not known, so nothing is
    /// started for them until the brokers were scanned.
    var unreachable: Set<String> = []
    /// The host is quitting: nothing is started any more.
    var stopping = false
    /// What each session's agent wrote lately, read for sign-in links (`HostEngine+SignIn`).
    var recentOutput: [String: RecentOutput] = [:]
}

/// The transport a driver was made over. The runtime hands the engine a driver, not its
/// transport; the engine needs the transport's process identity and, for a durable one,
/// why it was lost.
final class TransportBox: @unchecked Sendable {
    private let lock = NSLock()
    private var kept: (any AgentTransport)?

    var transport: (any AgentTransport)? { lock.withLock { kept } }

    func keep(_ transport: any AgentTransport) -> any AgentTransport {
        lock.withLock { kept = transport }
        return transport
    }
}

/// Driving sessions' agents: spawning or resuming one on demand, and stopping it.
extension HostEngine {
    /// `AgentFailure.refused` codes of the engine's own.
    static let stoppingCode = "host is stopping"
    static let inTerminalCode = "open in a terminal"
    static let unreachableCode = "agent unreachable"
    static let conversationInUseCode = "conversation in use"
    static let conversationIdCode = "conversation id"
    static let sessionEndedCode = "session ended"
    static let storeCode = "store"

    /// The session's live agent. One that is not running is spawned first: on a new
    /// conversation, or on the session's own when it has one (spec R6). Callers that arrive
    /// while a launch is under way wait for that launch, so there is one spawn.
    ///
    /// Refused for a session that is open in a terminal, whose agent may still run
    /// unreachable, or whose conversation another live session holds; and while the host quits.
    func ensureRunning(_ session: SessionInfo) async throws(AgentFailure) -> any AgentSession {
        if let live = registry.session(session.id) { return live }
        let launch: DriveState.Launch
        if let underway = drive.starting[session.id] {
            launch = underway
        } else {
            launch = Task { await self.launch(session) }
            drive.starting[session.id] = launch
        }
        return try await launch.value.get()
    }

    private func launch(_ session: SessionInfo) async -> Result<any AgentSession, AgentFailure> {
        defer { drive.starting[session.id] = nil }
        do throws(AgentFailure) {
            return .success(try await spawn(session))
        } catch {
            log("host: starting the agent of session \(session.id) failed (\(ClaudeSession.code(of: error)))")
            return .failure(error)
        }
    }

    private func spawn(_ session: SessionInfo) async throws(AgentFailure) -> any AgentSession {
        guard !drive.stopping else { throw .refused(Self.stoppingCode) }
        guard session.drive != .terminal else { throw .refused(Self.inTerminalCode) }
        // The terminal's side of the invariant: no hand-off under way, and the store, read
        // now, does not say the session is in a terminal.
        try refuseWhileInTerminal(session)
        guard !drive.unreachable.contains(session.id) else { throw .refused(Self.unreachableCode) }
        if let draining = drive.draining.removeValue(forKey: session.id) { await draining.value }
        let conversation = try launchConversation(of: session)
        let spec = try await launchSpec(for: session, conversation: conversation)
        let box = TransportBox()
        let makeTransport = runtime.makeTransport
        guard let driver = runtime.makeSession(spec, { box.keep(makeTransport($0)) }) else {
            throw .unsupported("no driver")
        }
        try await driver.start()
        await recordProcess(of: session.id, transport: box.transport)
        await seedHistory(of: session, from: driver, conversation: conversation)
        // The waits above let other work in: the session may have been ended, or the host quit.
        guard isKnown(session.id), !drive.stopping else {
            _ = await driver.stop()
            throw .refused(Self.sessionEndedCode)
        }
        let (id, events) = (session.id, driver.events)
        let pump = Task {
            for await event in events { await self.handle(event, from: id) }
        }
        // Never refused: this launch is the only one for the session (`ensureRunning`), and
        // it began because the session had no live agent.
        try? registry.insert(driver, pump: pump, transport: box.transport, for: id)
        drive.driven.insert(id)
        log("host: the agent of session \(id) runs (\(conversation.isNew ? "new conversation" : "resumed"))")
        return driver
    }

    /// The conversation a launch continues: the session's stored one, else a new one with
    /// the session's id. A stored id is checked again before it reaches a command line, and
    /// refused while another session holds the conversation.
    func launchConversation(of session: SessionInfo) throws(AgentFailure) -> AgentLaunchSpec.Conversation {
        let stored: String?
        let owner: String?
        do {
            stored = try store.launch(sessionId: session.id)?.conversationId
            owner = try stored.flatMap { try store.session(conversationId: $0) }
        } catch {
            throw .refused(Self.storeCode)
        }
        guard let stored else { return .new(id: session.id) }
        guard Self.isConversationId(stored) else { throw .refused(Self.conversationIdCode) }
        guard owner == session.id, registry.holder(of: stored) == nil else { throw .refused(Self.conversationInUseCode) }
        return .resume(id: stored)
    }

    /// What a driver starts the session's agent with: the agent's executable, the folder the
    /// session runs in (its worktree, when it has one), the model and effort it was started
    /// with, and the app's environment scrubbed of API keys with the login shell's `PATH`.
    ///
    /// `folderTrusted` only lets a driver ask the agent: the Codex driver loads a folder
    /// writable only when Codex's own user config records it as trusted. The engine has no
    /// say of its own, and Octopod's project list is never a statement of trust.
    func launchSpec(
        for session: SessionInfo, conversation: AgentLaunchSpec.Conversation
    ) async throws(AgentFailure) -> AgentLaunchSpec {
        let executable: String
        switch session.agent {
        case .claude: executable = config.claudePath
        case .codex:
            guard let path = config.codexPath else { throw .unsupported("codex not found") }
            executable = path
        case .unknown: throw .unsupported("unknown agent")
        }
        let stored: LaunchRecord?
        do {
            stored = try store.launchRecord(sessionId: session.id)
        } catch {
            throw .refused(Self.storeCode)
        }
        // Every stored session has a record: its folder is its project until a launch says otherwise.
        guard let record = stored else { throw .refused(Self.sessionEndedCode) }
        let directory = record.workingDirectory
        guard directory.hasPrefix("/") else { throw .launchFailed("working directory") }
        return AgentLaunchSpec(
            sessionId: session.id, agent: session.agent, executable: URL(fileURLWithPath: executable),
            workingDirectory: URL(fileURLWithPath: directory), conversation: conversation, mode: session.permissionMode,
            model: record.model, effort: record.effort, extraDirectories: [], folderTrusted: true,
            environment: AgentEnvironment.scrubbed(agentEnvironment(), path: await cleanedSessionPath()))
    }

    /// Remembers which process runs the session's agent, as the kernel names it now, so a
    /// later run can find it if this one dies (`reapOrphans`). A process whose program
    /// cannot be read is not recorded: it could never be matched.
    private func recordProcess(of sessionId: String, transport: (any AgentTransport)?) async {
        guard let identity = await transport?.identity() else { return }
        do {
            try store.saveProcess(identity, executable: orphanProbe.executable(identity.pid), sessionId: sessionId)
        } catch {
            log("host: recording the process of session \(sessionId) failed: \(error)")
        }
    }

    /// The conversation so far, for one this run did not drive (spec §4.5): it replaces what
    /// the timeline holds before any live event is handled. A driver that has no history
    /// leaves the timeline as it is.
    private func seedHistory(
        of session: SessionInfo, from driver: any AgentSession, conversation: AgentLaunchSpec.Conversation
    ) async {
        guard !conversation.isNew, !drive.driven.contains(session.id), let timeline else { return }
        do throws(AgentFailure) {
            let history = try await driver.history()
            await timeline.seed(sessionId: session.id, history: history)
        } catch {
            log("host: no history for session \(session.id) (\(ClaudeSession.code(of: error)))")
        }
    }

    // MARK: Conversations

    /// A conversation id as both agents write them: a UUID.
    static func isConversationId(_ id: String) -> Bool {
        LaunchRecord.isSafeId(id) && UUID(uuidString: id) != nil
    }

    /// Binds the live session to the conversation its agent reported at the handshake.
    /// False when it is refused: the id is not a conversation id, or another session, live
    /// or stored, holds the conversation. A store that cannot answer refuses too.
    func bindConversation(_ conversation: String, to sessionId: String) -> Bool {
        guard Self.isConversationId(conversation) else { return false }
        do {
            if let owner = try store.session(conversationId: conversation), owner != sessionId { return false }
            try registry.bind(conversation: conversation, to: sessionId)
            return true
        } catch {
            return false
        }
    }

    /// Stores the live session's conversation once it has a turn: from then on the agent
    /// has it on disk, and a later launch resumes it. Before its first turn a conversation
    /// may not exist for the agent, so a launch starts a new one.
    func keepConversation(of sessionId: String) {
        guard let conversation = registry.conversation(of: sessionId) else { return }
        do {
            guard try store.launch(sessionId: sessionId)?.conversationId?.lowercased() != conversation else { return }
            try store.setConversation(conversation, sessionId: sessionId)
        } catch {
            log("host: storing the conversation of session \(sessionId) failed: \(error)")
        }
    }

    // MARK: Stopping

    /// Stops the session's agent, if it has one or is getting one, and returns once its
    /// last event was handled. What `stop()` reports is not used: only `exited` says how
    /// the process ended. Never called from the session's own pump, which it waits for.
    func stopAgent(of sessionId: String) async {
        if let underway = drive.starting[sessionId] { _ = await underway.value }
        guard let (driver, pump) = registry.remove(sessionId) else { return }
        _ = await driver.stop()
        await pump.value
    }

    /// Lets go of the session's agent from inside its own pump: it is no longer the
    /// session's, and is stopped without waiting.
    func dropAgent(of sessionId: String) {
        let dropped = registry.remove(sessionId)
        drive.draining[sessionId] = dropped?.1
        Task { _ = await dropped?.0.stop() }
    }

    /// A removed session's drive state.
    func forgetDrive(of sessionId: String) {
        drive.timelines[sessionId] = nil
        drive.flushes.removeValue(forKey: sessionId)?.cancel()
        drive.driven.remove(sessionId)
        drive.draining[sessionId] = nil
        drive.restrictions[sessionId] = nil
        drive.unreachable.remove(sessionId)
        drive.recentOutput[sessionId] = nil
        backgroundTasks[sessionId] = nil
        _ = pending.cancelAll(sessionId: sessionId)
    }

    // MARK: - Test hooks

    var liveSessionIds: Set<String> { registry.liveIds }
}

extension AgentLaunchSpec.Conversation {
    var isNew: Bool {
        if case .new = self { return true }
        return false
    }
}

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
    /// The pump of an agent the engine stopped or let go of: the session gets no new agent
    /// until the old one's last event was handled, so one driver at a time writes a session.
    var draining: [String: Task<Void, Never>] = [:]
    /// Sessions that are being ended: nothing is started for them any more.
    var ending: Set<String> = []
    /// Counts launches: each registered driver has its own number (`SessionRegistry`).
    var launches = 0
    /// When each session's agent crashed lately (`CrashLoop`).
    var crashes: [String: CrashLoop] = [:]
    /// Sessions whose agent crashed, until an agent runs for them again (`HostEngine+Failures`).
    var crashed: Set<String> = []
    /// Sessions whose broker cannot keep their record, and why (`HostEngine+Failures`).
    var paused: [String: SessionPause] = [:]
    /// The host's own event log could not be written; clients were told once.
    var storeFailing = false
    /// The mode each live agent reported at its handshake. The session keeps the mode the
    /// user chose; an agent may run a narrower one (Codex in a folder it does not trust).
    var agentModes: [String: PermissionMode] = [:]
    /// Sessions whose conversation so far is in the timeline: read from disk for a cold
    /// one, or seeded from its driver.
    var seeded: Set<String> = []
    /// Sessions whose conversation on disk was looked for in this run (`seedColdHistory`).
    var looked: Set<String> = []
    /// The reads of a conversation on disk under way: a second caller waits for the first.
    var coldReads: [String: Task<Void, Never>] = [:]
    var restrictions: [String: SessionRestriction] = [:]
    /// Sessions whose broker was lost: what their agent does is not known, so nothing is
    /// started for them until the brokers were scanned.
    var unreachable: Set<String> = []
    /// The host is quitting: nothing is started any more.
    var stopping = false
    /// Restored sessions whose events are still a replay (`ReplayGate`).
    var gate = ReplayGate()
    /// The requests a restored session's replay showed, by session, until the restore is
    /// settled (`settleRestore`): the newest per request id, in the order they came.
    var replayed: [String: [ApprovalRequest]] = [:]
    /// Sessions whose broker's journal is being read to its end (`collect`): their events
    /// end with the agent, which is gone.
    var collecting: Set<String> = []
    /// The generation of each collection's driver once registered: only its pump's end
    /// finishes the collection (`eventsEnded`).
    var collectors: [String: Int] = [:]
    /// Who waits for a restore to be settled (`reattach`).
    var settleWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// Who waits for a collection to end (`collect`), by waiter: true once it ended, false
    /// when `collectLimit` ran out first.
    var collectWaiters: [String: [UUID: CheckedContinuation<Bool, Never>]] = [:]
    /// The longest anyone waits for a collection (`collected`): the start-up goes on after
    /// it, and a user's request is refused.
    /// Sessions with an untrusted helper folder and no recorded agent that were offered to
    /// be set aside (`endUntrusted`): the next end sets them aside.
    var setAsideOffered: Set<String> = []
    /// The start found `agents` there and could not read it (`BrokerScanReport.unreadable`):
    /// a stop that is not proven says so (`agentsUnreadableNotice`) until a look at one
    /// session's folder answers anything else.
    var agentsUnreadable = false
    /// The deletion of a session's broker folder after its agent ended: a new broker for
    /// the session waits for it (a launch needs a folder without a journal).
    var folderRemovals: [String: Task<Void, Never>] = [:]
    /// Sessions the host knows only from a broker scan (none is stored for them), and
    /// stored sessions whose broker could not be stopped: housekeeping keeps their folders.
    var brokerOnly: Set<String> = []
    /// The start-up scan and collection run: housekeeping waits for it.
    var reattaching = false
    /// Sessions whose stop is being proven (`stopAgent`): their folder stays until it is.
    var proving: Set<String> = []
    /// A restored session's history, held until its replay is in the timeline (`mergeHistory`).
    var attachHistory: [String: HeldHistory] = [:]
    /// The ids of the items a restored session's replay showed, while its history is held.
    var replayedIds: [String: Set<String>] = [:]
    /// How long the start-up waits for one re-attached session's restore to be settled.
    var settleLimit: Duration = .seconds(30)
    var collectLimit: Duration = .seconds(30)
    /// What each session's agent wrote lately, read for sign-in links (`HostEngine+SignIn`).
    var recentOutput: [String: RecentOutput] = [:]
    /// How a scheduled flush of streamed text waits out `HostEngine.flushDelay`. A real sleep
    /// in the app; tests pass a clock they move, so the cadence follows the engine's time.
    var flushWait: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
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
    static let alreadyRunningCode = "already running"
    static let unrecordedCode = "process not recorded"
    static let crashLoopCode = "crash loop"
    /// The session's journal is still being read (`collect`), past `DriveState.collectLimit`.
    static let collectingCode = "reading journal"
    static let collectingMessage = "Octopod is still reading what this session's agent did while Octopod was away. Try again in a moment."
    static let noReadyStep = "no ready"

    /// The driver of the session's live agent, for a check or a request that must not reach
    /// a collection: a session whose journal is being read (`drive.collecting`) has no agent,
    /// whatever its registered driver (Z3 M-1).
    func liveDriver(_ sessionId: String) -> (any AgentSession)? {
        drive.collecting.contains(sessionId) ? nil : registry.session(sessionId)
    }

    /// The session's live agent. One that is not running is spawned first: on a new
    /// conversation, or on the session's own when it has one (spec R6). Callers that arrive
    /// while a launch is under way wait for that launch, so there is one spawn.
    ///
    /// Refused for a session that is open in a terminal, whose agent may still run
    /// unreachable, or whose conversation another live session holds; and while the host quits.
    func ensureRunning(_ session: SessionInfo, use: BrokerRuntime.Use = .launch) async throws(AgentFailure) -> any AgentSession {
        // A collection's driver reads a journal of an agent that is gone: never a live one.
        try await awaitCollection(of: session.id)
        if let live = registry.session(session.id) { return live }
        let launch: DriveState.Launch
        if let underway = drive.starting[session.id] {
            launch = underway
        } else {
            launch = Task { await self.launch(session, use: use) }
            drive.starting[session.id] = launch
        }
        return try await launch.value.get()
    }

    private func launch(_ session: SessionInfo, use: BrokerRuntime.Use) async -> Result<any AgentSession, AgentFailure> {
        defer { drive.starting[session.id] = nil }
        do throws(AgentFailure) {
            return .success(try await spawn(session, use: use))
        } catch {
            log("host: starting the agent of session \(session.id) failed (\(error.logWord))")
            return .failure(error)
        }
    }

    /// One launch: admitted, spawned, handshaken, bound, recorded and only then registered
    /// with its pump. Any failure after the process started stops it before this throws,
    /// and the stop counts only when the driver's `exited` was read with no broker failure
    /// (`stopUnregistered`). Otherwise the session is unreachable and its recorded process
    /// is kept. An agent that was attached (`use == .attach`), or that the quitting host
    /// leaves to its broker, is let go of instead (`release`), unless its session was ended.
    ///
    /// `launch` starts a new broker; `attach` re-attaches to the one that runs the agent (a
    /// restore: its events are a replay until the gate ends). A session whose broker was
    /// lost is looked at first (`recheckBroker`), and so is every session a launch would run
    /// as a process of the host's own (without this build's broker program): one found
    /// running is attached, never launched a second time. The session stays unreachable
    /// until an attach registers; one that fails after the agent was reached leaves it so,
    /// with `notReattachedNotice`.
    func spawn(_ session: SessionInfo, use: BrokerRuntime.Use) async throws(AgentFailure) -> any AgentSession {
        let direct = runtime.broker.map { !$0.launches } ?? false
        if use == .launch, drive.unreachable.contains(session.id) || direct, !drive.stopping {
            switch await recheckBroker(of: session.id) {
            case .attach: return try await spawn(session, use: .attach)
            case .collect: guard await collect(session) else { throw .refused(Self.collectingCode) }
            case .clear, .unreachable, .untrusted: break
            }
        }
        try admit(session, use: use)
        // One writer: the last agent's final events are handled before another one starts.
        if let draining = drive.draining[session.id] {
            await draining.value
            if drive.draining[session.id] == draining { drive.draining[session.id] = nil }
        }
        if let removal = drive.folderRemovals.removeValue(forKey: session.id) { await removal.value }
        let conversation = try launchConversation(of: session)
        let spec = try await launchSpec(for: session, conversation: conversation)
        // A new agent never resumes what an old terminal may run, nor before the terminals
        // were listed once. One that already runs under its broker is attached; a terminal
        // that may run its conversation then holds the session (`markConflicts`).
        if use == .launch, case .resume(let id) = conversation {
            try lingeringHold(agent: session.agent, conversation: id, folder: spec.workingDirectory.path)
        }
        let box = TransportBox()
        guard let driver = runtime.makeSession(spec, transportMaker(for: session, use: use, box: box)) else {
            throw .unsupported("no driver")
        }
        if use == .attach { drive.gate.begin(session.id) }
        // Whatever the driver replays or seeds (an attach's replay, a resume's history), the
        // Supervisor's messages keep their mark: the stored marks go in first.
        await restoreAuthors(of: session.id)
        do throws(AgentFailure) {
            try await driver.start()
        } catch {
            endGate(of: session.id)
            if use == .attach { noteRefusedAttach(session, error) }
            return try await startFailed(error, session: session, use: use, transport: box.transport)
        }
        var exited = false
        do throws(AgentFailure) {
            let greeting = try await greeting(of: driver, for: session.id, use: use, exited: &exited)
            try await recordProcess(of: session.id, transport: box.transport)
            if use == .attach {
                await holdHistory(of: session, from: driver, conversation: conversation, transport: box.transport)
            } else {
                await seedHistory(of: session, from: driver, conversation: conversation)
            }
            let replayed = use == .attach ? await (driver as? any EventCounting)?.emittedEvents ?? 0 : 0
            // The waits above let other work in: the session may have been ended, or the host quit.
            guard isKnown(session.id) else { throw .refused(Self.sessionEndedCode) }
            try admit(session, use: use)
            try register(driver, transport: box.transport, greeting: greeting, for: session.id)
            // Its agent is the one this driver holds: the session is reachable again.
            drive.unreachable.remove(session.id)
            forgetLingering(session.id)
            // An attached agent's conversation was started by an earlier run: never fresh.
            if use == .launch, conversation.isNew { noteFreshConversation(greeting.conversation) }
            if use == .attach { await markConflicts() }
            if drive.gate.expect(session.id, events: replayed) { await settleRestore(of: session.id) }
        } catch {
            endGate(of: session.id)
            if drive.stopping || (use == .attach && error != .refused(Self.sessionEndedCode)) {
                // Left to its broker: it runs on, and a later scan finds it. Until then
                // nothing else is started for the session (a journal being collected is
                // kept by `collect` instead).
                await release(driver)
                if !drive.stopping, !drive.collecting.contains(session.id), !drive.unreachable.contains(session.id) {
                    await leaveUnreachable(session.id, notice: Self.notReattachedNotice)
                }
                throw error
            }
            // The driver has no pump: its exit is read here. Unless it is seen, the agent
            // may still run, and nothing is started for the session, here or in a terminal.
            let gone = await stopUnregistered(driver, exited: exited)
            if !gone {
                drive.unreachable.insert(session.id)
                log("host: the agent of a failed launch of session \(session.id) was not seen to exit; it may still run")
            }
            // Not seen to exit: whatever is recorded for the session stays as it is, so the
            // reaper can find the agent of this launch if this launch recorded it.
            if gone {
                if error == .refused(Self.alreadyRunningCode) {
                    // Another agent runs for the session: its process is the recorded one.
                    try? await recordProcess(of: session.id, transport: registry.transport(session.id))
                } else {
                    forgetProcess(of: session.id)
                }
            }
            throw error
        }
        log("host: the agent of session \(session.id) runs (\(Self.howStarted(use, conversation)))")
        return driver
    }

    /// Whether anything may be started for the session now. An attach starts no agent: it
    /// may reach one of a session that is unreachable.
    private func admit(_ session: SessionInfo, use: BrokerRuntime.Use) throws(AgentFailure) {
        guard !drive.stopping else { throw .refused(Self.stoppingCode) }
        guard !drive.ending.contains(session.id) else { throw .refused(Self.sessionEndedCode) }
        guard session.drive != .terminal else { throw .refused(Self.inTerminalCode) }
        // The terminal's side of the invariant: no hand-off under way, and the store, read
        // now, does not say the session is in a terminal.
        try refuseWhileInTerminal(session)
        guard use == .attach || !drive.unreachable.contains(session.id) else { throw .refused(Self.unreachableCode) }
        guard !isCrashLooping(session.id) else { throw .refused(Self.crashLoopCode) }
    }

    /// What the driver emitted up to its `ready`, which both drivers emit before `start()`
    /// returns. The conversation it reports must be a conversation id that no other
    /// session holds, stored or live: the check runs before the pump exists, so a refused
    /// agent never changes the session. A driver that ends without `ready` is refused too.
    /// An old terminal on the conversation refuses a launch, not an attach: that agent runs
    /// already, and the terminal stays listed.
    private func greeting(
        of driver: any AgentSession, for sessionId: String, use: BrokerRuntime.Use, exited: inout Bool
    ) async throws(AgentFailure) -> (events: [AgentEvent], conversation: String) {
        var events: [AgentEvent] = []
        for await event in driver.events {
            events.append(event)
            // Read here, it cannot be read again by whoever stops the driver.
            if case .exited = event { exited = true }
            guard case .ready(let ready) = event else { continue }
            guard Self.isConversationId(ready.conversationId) else { throw .refused(Self.conversationIdCode) }
            guard conversationIsFree(ready.conversationId, for: sessionId, countingTerminals: use == .launch) else {
                throw .refused(Self.conversationInUseCode)
            }
            return (events, ready.conversationId)
        }
        throw .handshakeFailed(Self.noReadyStep)
    }

    /// Registers the driver with the pump that feeds its events to the engine, the
    /// greeting first. A registry that refuses (the session got an agent, or the
    /// conversation a holder, meanwhile) fails the launch, and the pump handles nothing.
    private func register(
        _ driver: any AgentSession, transport: (any AgentTransport)?,
        greeting: (events: [AgentEvent], conversation: String), for id: String
    ) throws(AgentFailure) {
        drive.launches += 1
        let (generation, early, events) = (drive.launches, greeting.events, driver.events)
        let pump = Task {
            guard !Task.isCancelled else { return }
            for event in early { await self.pumped(event, from: id, generation: generation) }
            for await event in events { await self.pumped(event, from: id, generation: generation) }
            await self.eventsEnded(of: id, generation: generation)
        }
        do {
            try registry.insert(
                driver, pump: pump, transport: transport, generation: generation, conversation: greeting.conversation, for: id)
        } catch {
            pump.cancel()
            throw .refused(Self.code(of: error))
        }
        drive.driven.insert(id)
        drive.seeded.insert(id)
        if drive.collecting.contains(id) { drive.collectors[id] = generation }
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
            // Where the config names none, the one the agent inventory found (the Resume list).
            let found = await lifecycle?.inventory.probe(.codex)?.path
            guard let path = config.codexPath ?? found else { throw .unsupported("codex not found") }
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
            model: record.model, effort: record.effort, extraDirectories: compose.extraDirectories[session.id] ?? [],
            folderTrusted: true,
            environment: AgentEnvironment.scrubbed(agentEnvironment(), path: await cleanedSessionPath()),
            gitRoot: Self.gitRoot(of: session.projectPath), lastAppliedPolicy: storedPolicy(of: session.id),
            uploadFolder: uploadFolder(of: session.id))
    }

    /// Why the registry refused a driver, as the launch's refusal.
    static func code(of refusal: RegistryError) -> String {
        switch refusal {
        case .alreadyRunning: alreadyRunningCode
        case .conversationInUse: conversationInUseCode
        }
    }

    /// Remembers which process runs the session's agent, as the kernel names it now, so a
    /// later run can find it if this one dies (`reapOrphans`). A process that cannot be
    /// recorded (its program cannot be read, or the store fails) fails the launch: if the
    /// host died, nothing could ever find it again. A driver without a process of its own
    /// has nothing to record.
    private func recordProcess(of sessionId: String, transport: (any AgentTransport)?) async throws(AgentFailure) {
        guard let identity = await transport?.identity() else { return }
        guard let program = orphanProbe.executable(identity.pid) else { throw .refused(Self.unrecordedCode) }
        do {
            try store.saveProcess(identity, executable: program, sessionId: sessionId)
        } catch {
            log("host: recording the process of session \(sessionId) failed: \(error)")
            throw .refused(Self.storeCode)
        }
    }

    /// The session's agent is gone, or never got as far as running for the engine.
    func forgetProcess(of sessionId: String) {
        do {
            try store.saveProcess(nil, executable: nil, sessionId: sessionId)
        } catch {
            log("host: forgetting the process of session \(sessionId) failed: \(error)")
        }
    }

    /// The conversation so far, for one this run did not drive (spec §4.5): it replaces what
    /// the timeline holds before any live event is handled. A driver that has no history
    /// leaves the timeline as it is.
    private func seedHistory(
        of session: SessionInfo, from driver: any AgentSession, conversation: AgentLaunchSpec.Conversation
    ) async {
        guard !conversation.isNew, !drive.seeded.contains(session.id), let timeline else { return }
        do throws(AgentFailure) {
            let history = try await driver.history()
            await timeline.seed(sessionId: session.id, history: history)
        } catch {
            log("host: no history for session \(session.id) (\(error.logWord))")
        }
    }

    /// The session's project when it is a Git repository (it has a `.git` entry), which is
    /// also the repository a worktree session's checkout belongs to.
    static func gitRoot(of projectPath: String) -> URL? {
        let project = URL(fileURLWithPath: projectPath)
        return FileManager.default.fileExists(atPath: project.appendingPathComponent(".git").path) ? project : nil
    }

    /// Puts the conversation of a session that has no agent into its timeline, once per
    /// run: read from what its agent left on disk (`ColdHistory`), off this actor. Nothing
    /// is read for a session this run has driven or seeded, one without a stored
    /// conversation, or an engine without a home. A call while the read is under way waits
    /// for it, so it finds what the read seeded.
    func seedColdHistory(of session: SessionInfo) async {
        if let reading = drive.coldReads[session.id] { return await reading.value }
        guard !drive.looked.contains(session.id) else { return }
        let reading = Task { await self.readColdHistory(of: session) }
        drive.coldReads[session.id] = reading
        await reading.value
        drive.coldReads[session.id] = nil
    }

    private func readColdHistory(of session: SessionInfo) async {
        guard let timeline, let agentHome, !drive.seeded.contains(session.id), !drive.looked.contains(session.id),
              registry.session(session.id) == nil,
              let record = try? store.launchRecord(sessionId: session.id), let conversation = record.conversationId,
              Self.isConversationId(conversation)
        else { return }
        drive.looked.insert(session.id)
        let (agent, cwd) = (session.agent, record.workingDirectory)
        let history = await Task.detached {
            ColdHistory.read(agent: agent, conversationId: conversation, cwd: cwd, home: agentHome)
        }.value
        // An agent may have started meanwhile: its driver's history, or its events, win.
        guard !history.isEmpty, !drive.driven.contains(session.id), isKnown(session.id) else { return }
        drive.seeded.insert(session.id)
        await restoreAuthors(of: session.id)
        await timeline.seed(sessionId: session.id, history: history)
    }

    // MARK: Conversations

    /// A conversation id as both agents write them: a UUID.
    static func isConversationId(_ id: String) -> Bool {
        LaunchRecord.isSafeId(id) && UUID(uuidString: id) != nil
    }

    /// No other session holds `conversation`: neither a stored one, nor a live one, nor
    /// (unless `countingTerminals` is false) a terminal session from before the update
    /// (`lingeringHolder`). A store that cannot answer says "held".
    func conversationIsFree(_ conversation: String, for sessionId: String, countingTerminals: Bool = true) -> Bool {
        guard !countingTerminals || lingeringHolder(of: conversation) == nil else { return false }
        do {
            if let owner = try store.session(conversationId: conversation), owner != sessionId { return false }
        } catch {
            return false
        }
        return registry.holder(of: conversation).map { $0 == sessionId } ?? true
    }

    /// Binds the live session to a conversation its agent reports after its handshake.
    /// False when it is refused: the id is not a conversation id, or another session, live
    /// or stored, holds the conversation.
    func bindConversation(_ conversation: String, to sessionId: String) -> Bool {
        guard Self.isConversationId(conversation), conversationIsFree(conversation, for: sessionId) else { return false }
        return (try? registry.bind(conversation: conversation, to: sessionId)) != nil
    }

    /// Stores the live session's conversation once the agent has taken a message for it (a
    /// send was accepted, or a turn began): from then on the agent has it on disk, and a
    /// later launch resumes it. Before that a conversation may not exist for the agent, so a
    /// launch starts a new one.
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
    /// last event was handled. Until then the pump is parked in `drive.draining`, so a
    /// launch that arrives meanwhile waits for it. What `stop()` reports is not used: only
    /// `exited` says how the process ended. Never called from the session's own pump.
    ///
    /// Returns whether the stop is proven: a durable transport reports no failure after it,
    /// or, with no driver, nothing runs for the session (`stopColdAgent`: a broker an
    /// earlier run left is attached and stopped). False leaves the session unreachable.
    /// `ending` is true only for "End session" (`stopColdAgent`).
    @discardableResult
    func stopAgent(of sessionId: String, ending: Bool = false) async -> Bool {
        // A collection's driver is never stopped: its journal is read to its end first,
        // then the stop goes on as for any session without a driver.
        guard await collected(sessionId) else { return false }
        if let underway = drive.starting[sessionId] { _ = await underway.value }
        let transport = registry.transport(sessionId)
        guard let (driver, pump) = registry.remove(sessionId) else { return await stopColdAgent(of: sessionId, ending: ending) }
        drive.draining[sessionId] = pump
        drive.proving.insert(sessionId)
        _ = await driver.stop()
        await pump.value
        if drive.draining[sessionId] == pump { drive.draining[sessionId] = nil }
        drive.proving.remove(sessionId)
        guard await confirmStopped(sessionId, transport: transport) else { return false }
        // Its broker's folder goes once it is free, now that the stop is proven.
        if transport is any DurableTransport { removeFolderWhenFree(of: sessionId) }
        return true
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
        drive.ending.remove(sessionId)
        drive.crashes[sessionId] = nil
        drive.paused[sessionId] = nil
        drive.crashed.remove(sessionId)
        drive.agentModes[sessionId] = nil
        drive.seeded.remove(sessionId)
        drive.looked.remove(sessionId)
        drive.restrictions[sessionId] = nil
        drive.unreachable.remove(sessionId)
        forgetLingering(sessionId)
        lingering.conflicts[sessionId] = nil
        endGate(of: sessionId)
        drive.replayed[sessionId] = nil
        drive.collecting.remove(sessionId)
        drive.collectors[sessionId] = nil
        wakeCollectWaiters(of: sessionId)
        drive.setAsideOffered.remove(sessionId)
        drive.attachHistory[sessionId] = nil
        drive.replayedIds[sessionId] = nil
        drive.recentOutput[sessionId] = nil
        backgroundTasks[sessionId] = nil
        compose.forget(sessionId: sessionId)
        _ = pending.cancelAll(sessionId: sessionId)
    }

}

extension AgentLaunchSpec.Conversation {
    var isNew: Bool {
        if case .new = self { return true }
        return false
    }
}

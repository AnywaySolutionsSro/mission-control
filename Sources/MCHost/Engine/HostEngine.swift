import Foundation
import MCCore
import MCProtocol

/// The host's brain: hook intake → rules → pending decisions → the user's decision → the
/// hook's reply, plus sessions, projects, ntfy and the event stream clients subscribe to.
///
/// Fail safe: any error in the decision path yields a reply without a verdict, so Claude
/// shows its normal prompt. Only the rules engine's `.allow` or an explicit user decision
/// ever allows.
public actor HostEngine {
    public static let defaultGracePeriod: Duration = .seconds(10)
    public static let defaultEventsKept = 10_000
    /// Snapshots carry at most this many pending decisions, the oldest first.
    public static let maxSnapshotPending = 200
    /// Prompts and text sent to a session.
    public static let maxTextBytes = 10_240
    /// User messages attached to a decision.
    public static let maxMessageLength = 500
    /// Messages buffered per subscriber; a subscriber that falls further behind is dropped
    /// and gets a fresh snapshot when it reconnects.
    static let subscriberBuffer = 1_024
    static let snapshotInterval: TimeInterval = 60
    static let maxTaskLength = 200
    static let expiredReason = "answered in terminal or session ended"
    static let unannouncedReason = "host could not announce the decision"
    /// `DecisionRecord.ruleReason` when no rule covers the request.
    public static let undecidedReason = "not covered by rules"
    /// Snapshots carry at most this many resolved decisions, the newest first.
    public static let maxSnapshotResolved = 50
    /// Notifications that really ask the user for something. Not `idle_prompt`: Claude Code
    /// sends it about a minute after any turn ends, even while a background shell it will
    /// continue from is still running, so it said "waiting on you" when nothing was asked.
    static let attentionTypes: Set<String> = ["agent_needs_input", "elicitation_dialog"]

    let store: Store
    private let rules: RuleEngine
    let tmux: TmuxController
    private var notifier: NtfyNotifier?
    /// "Approve from phone" while it is on (`HostEngine+Phone`).
    var phone: PhoneApprovals?
    /// Pending decisions whose hook ran inside the session's checkout (`notePhoneScope`).
    var hooksInProject: Set<UUID> = []
    let paths: HostPaths
    private(set) var config: HostConfig
    let hookBinary: URL
    let clock: @Sendable () -> Date
    private let gracePeriod: Duration
    private let eventsKept: Int
    let log: @Sendable (String) -> Void
    /// The `PATH` new sessions get (the login shell's); nil leaves tmux's own.
    let sessionPath: @Sendable () async -> String?
    /// Serves session conversations; `nil` answers timeline requests with an error.
    let timeline: TimelineService?
    /// The project-page supervisor; `nil` answers its messages with an error.
    let supervisor: SupervisorService?

    var waiters = DecisionWaiters()
    private var subscribers: [UUID: AsyncStream<ServerMessage>.Continuation] = [:]
    private var lastSeq: Int64 = 0
    private var lastSnapshotAt: Date?
    /// The subscribers that connected through `mc-relay`: someone is at a laptop.
    private var remoteSubscribers: Set<UUID> = []
    /// How many remote clients are connected. The Studio's own window does not count:
    /// it is open whether or not anyone sits at it.
    var remoteClientCount: Int { remoteSubscribers.count }
    /// Sessions whose agent reported `SessionEnd`: reconciled away as soon as tmux has
    /// no session for them, without waiting out `sessionStartGrace`.
    var endedSessions: Set<String> = []
    /// The subscription limits the status line last reported, shared by every session.
    var usage: SubscriptionUsage?

    let dialogs: DialogWatcher
    /// Session worktrees and the Git panel (`HostEngine+Git`).
    let git: GitService
    /// Computes a session's changes for the review (`HostEngine+Review`).
    let review = ChangeReview()
    /// Where the review's file text is read: never on this actor.
    var reviewReads = BlockingReads(label: "MCHost.review-reads")
    let dialogTiming: DialogTiming
    /// Sessions stuck on a screen the host does not recognise (`SessionInfo.needsTerminal`).
    /// Kept in memory: after a restart the next stall check finds them again.
    var needsTerminal: Set<String> = []
    /// When each session last had a hook or input from the user.
    var lastSeen: [String: Date] = [:]
    /// Trust questions on screen, and which sessions' agents have run (`HostEngine+Dialogs`).
    var dialogState = DialogState()
    /// Codex sessions that have reported a hook (HostEngine+CodexHook.swift).
    var codexHooksSeen: Set<String> = []
    /// Agents, sign-in, restarts and updates (Lifecycle/); nil refuses those requests.
    let lifecycle: AgentLifecycle?
    var lifecycleRuntime = LifecycleRuntime()
    /// Coalesces the phone pushes that are not approvals.
    var pushGate = PushGate()
    /// How many devices never seen before may be recorded (`HostEngine+Clients`).
    var newDevices = NewDeviceLimiter()
    /// Checks laptops' presence proofs and remembers the ones used (`HostEngine+Presence`).
    var presence = PresenceGate()
    /// Session artifacts (`HostEngine+Artifacts`).
    var artifacts = ArtifactService()
    /// Composer attachments (`HostEngine+Attachments`), made on first use.
    var attachments: AttachmentService?
    /// Reads Claude sessions' background work (`HostEngine+Background`); nil tracks none.
    let background: BackgroundTaskWatch?
    /// Each session's background work as last read; absent means none or unknown.
    var backgroundTasks: [String: [BackgroundTaskInfo]] = [:]
    /// AI leftovers on the Studio's disk (`HostEngine+Housekeeping`).
    var housekeeping = HousekeepingState()
    /// Project logos (`HostEngine+Logos`).
    lazy var logos = ProjectLogoStore(directory: paths.logosDir)

    public init(
        store: Store,
        rules: RuleEngine,
        tmux: TmuxController,
        notifier: NtfyNotifier?,
        paths: HostPaths,
        config: HostConfig,
        hookBinary: URL,
        clock: @escaping @Sendable () -> Date,
        gracePeriod: Duration = HostEngine.defaultGracePeriod,
        eventsKept: Int = HostEngine.defaultEventsKept,
        log: @escaping @Sendable (String) -> Void = { _ in },
        sessionPath: @escaping @Sendable () async -> String? = { nil },
        dialogTiming: DialogTiming = .standard,
        timeline: TimelineService? = nil,
        supervisor: SupervisorService? = nil,
        lifecycle: AgentLifecycle? = nil,
        git: GitService? = nil,
        background: BackgroundTaskWatch? = nil
    ) {
        self.lifecycle = lifecycle
        self.background = background
        self.git = git ?? GitService(hostRoot: paths.root, tools: .locate(), clock: clock, log: log)
        self.dialogs = DialogWatcher(tmux: tmux)
        self.dialogTiming = dialogTiming
        self.sessionPath = sessionPath
        self.timeline = timeline
        self.supervisor = supervisor
        self.store = store
        self.rules = rules
        self.tmux = tmux
        self.notifier = notifier
        self.paths = paths
        self.config = config
        self.hookBinary = hookBinary
        self.clock = clock
        self.gracePeriod = gracePeriod
        self.eventsKept = eventsKept
        self.log = log
    }

    /// Applies edited settings while running: the project roots, ntfy and the supervisor's
    /// limits. The `claude`, `codex` and `tmux` executables stay as they were at start.
    /// Every client then hears the supervisor's budget again: it also changes when only
    /// the stored API key did.
    public func reconfigure(_ edited: HostConfig, notifier: NtfyNotifier?) async {
        config.projectRoots = edited.projectRoots
        config.ntfy = edited.ntfy
        config.supervisor = edited.supervisor
        config.housekeeping = edited.housekeeping
        config.defaultAgent = edited.defaultAgent
        config.claudeDefaults = edited.claudeDefaults
        config.codexDefaults = edited.codexDefaults
        self.notifier = notifier
        guard let supervisor else { return }
        await supervisor.reconfigure(budget: SupervisorBudgetConfig(edited.supervisor))
        broadcast(.supervisorBudget(await supervisor.budgetSnapshot()))
    }

    /// The projects under the configured roots (`nil` when they cannot be scanned): the
    /// only ones a session can start in or the supervisor can open.
    public func knownProjects() -> [ProjectInfo]? {
        scanProjects()
    }

    /// The supervisor's switch and limits as last loaded (they change on `reconfigure`).
    public var supervisorConfig: SupervisorConfig { config.supervisor }

    /// Points the settings of earlier sessions at `hookBinary`, cleans up after sessions
    /// that ended while the host was away or marks them interrupted when `cause` says the
    /// Studio or host restarted under them (`recoverSessions`), deletes orphaned settings
    /// files, prunes old resolved decisions, and gives decisions left pending by an earlier
    /// run a grace period in which their hooks can re-attach. Runs before any client can
    /// start a session.
    public func start(after cause: RestartCause = .clean) async throws {
        try rewriteSettings()
        try await recoverSessions(after: cause)
        try await restoreAgentState()
        await sweepWorktrees()
        removeOrphanSettings()
        await sweepAttachmentsIfDue()
        pruneDecisions()
        for decision in try store.pendingDecisions() where waiters.count(for: decision.id) == 0 {
            startGrace(for: decision.id)
        }
    }

    /// Sessions started by an earlier run (possibly from an app bundle that has since moved)
    /// get settings that run the current hook binary. Best effort per session. Claude Code
    /// may have read its hooks at start, so a running session can still need a restart.
    private func rewriteSettings() throws {
        let settings = try WorkerSettings.make(hookBinary: hookBinary)
        for session in try store.sessions() {
            do {
                if try paths.rewriteSettings(settings, sessionId: session.id) {
                    log("host: settings of session \(session.id) now run \(hookBinary.path)")
                }
            } catch {
                log("host: could not rewrite the settings of session \(session.id): \(error)")
            }
        }
    }

    // MARK: - Hooks

    public func handleHook(_ envelope: HookEnvelope) async -> HookReply {
        let none = HookReply(verdict: nil, message: nil, requestId: envelope.requestId)
        noteHook(from: envelope.sessionId)
        noteRun(envelope)
        noteActivity(of: envelope.sessionId)
        bindConversation(of: envelope)
        switch envelope.kind {
        case .permissionRequest:
            return await permission(envelope) ?? none
        case .notification:
            notification(envelope)
        case .stop:
            await refreshBackground(of: envelope.sessionId)
            // With work still running in the background Claude continues by itself: not finished.
            if let session = setStatus(of: envelope.sessionId, to: .idle), !hasBackgroundWork(session.id) {
                notify(.finished, session: session)
            }
        case .stopFailure:
            if let session = setStatus(of: envelope.sessionId, to: .errored) {
                notify(AttentionPush.kind(forStopError: envelope.payload["error"]?.stringValue), session: session)
            }
            await noteStopFailure(envelope)
        case .sessionStart, .preToolUse:
            // Both agents report these two; each has its own handling.
            await sharedLifecycle(envelope)
        case .userPromptSubmit, .preCompact:
            markWorking(envelope.sessionId)
        case .postToolUse, .postToolUseFailure:
            toolFinished(envelope)
            await refreshBackground(of: envelope.sessionId)
        case .subagentStart, .subagentStop:
            // Not activity of the session itself: Claude runs a prompt-suggestion subagent after
            // every Stop, which would flip an idle session back to working (live test, B1/M1).
            break
        case .postCompact:
            // Compaction is over; the turn goes on and its next hook says what happens.
            break
        case .sessionEnd:
            await sessionEnded(envelope)
        case .statusLine:
            statusLine(envelope)
        }
        return none
    }

    /// `nil` means no decision.
    private func permission(_ envelope: HookEnvelope) async -> HookReply? {
        do {
            if let existing = try store.decision(requestId: envelope.requestId.uuidString) {
                // A request id only re-attaches or replays for the session and tool that made it.
                guard existing.sessionId == envelope.sessionId,
                      existing.toolName == envelope.payload["tool_name"]?.stringValue
                else { return nil }
                let input = envelope.payload["tool_input"]
                guard existing.status == .pending else { return Self.reply(for: existing, input: input) }
                waiters.note(input: existing.question == nil ? nil : input, for: existing.id)
                return await wait(for: existing.id, requestId: envelope.requestId)
            }
            guard let session = try session(envelope.sessionId),
                  let tool = envelope.payload["tool_name"]?.stringValue, !tool.isEmpty
            else { return nil }
            let input = envelope.payload["tool_input"] ?? .null
            // A question is the user's to answer: never the rules' (nor any mode's) to decide.
            if tool == QuestionLimits.toolName { return try await ask(envelope, input: input, in: session) }
            let root = URL(fileURLWithPath: session.projectPath)
            let headline = Headline.make(toolName: tool, input: input, project: root.lastPathComponent)
            let now = clock()
            // Claude's live shell cwd from the hook payload, never the project directory.
            let cwd = envelope.payload["cwd"]?.stringValue.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
            let outcome = rules.evaluate(toolName: tool, toolInput: input, projectRoot: checkoutRoot(of: session), cwd: cwd)
            let (allowedBy, ruleReason) = Self.classify(outcome)
            let detail = Headline.detail(toolName: tool, input: input)
            let record = DecisionRecord(
                id: UUID(), sessionId: session.id, requestId: envelope.requestId.uuidString, toolName: tool,
                headline: headline, detail: detail.text,
                status: allowedBy == nil ? .pending : .allowed, decidedBy: allowedBy.map { .rule($0) },
                reason: nil, createdAt: now, decidedAt: allowedBy == nil ? nil : now,
                ruleReason: ruleReason, detailTruncated: detail.truncated
            )
            try store.insert(record)
            guard allowedBy == nil else {
                // Rule decisions show in "Decided for you"; announcing is best effort.
                announceResolution(record)
                return Self.reply(for: record)
            }
            try announce(record, in: session)
            notePhoneScope(of: record.id, cwd: cwd, root: checkoutRoot(of: session))
            notifyPhone(of: record, tool: tool, project: root.lastPathComponent)
            return await wait(for: record.id, requestId: envelope.requestId)
        } catch {
            log("host: permission request failed, no decision: \(error)")
            return nil
        }
    }

    /// The allowing rule, or why the user must decide.
    private static func classify(_ outcome: RuleOutcome) -> (allowedBy: String?, ruleReason: String?) {
        switch outcome {
        case .allow(let rule): (rule, nil)
        case .escalate(let reason): (nil, reason)
        case .undecided: (nil, undecidedReason)
        }
    }

    func announce(_ record: DecisionRecord, in session: SessionInfo) throws {
        do {
            try emit(.decisionCreated(record))
            try transition(session, to: .waitingOnMe)
        } catch {
            // Nobody may decide what clients never saw; the hook falls back to the terminal.
            try? store.expire(id: record.id, at: clock(), reason: Self.unannouncedReason)
            throw error
        }
    }

    /// Suspends until the decision is resolved. Cancelling the task (the hook connection
    /// closed) detaches this waiter and, once no waiter is left, starts the grace period.
    func wait(for decision: UUID, requestId: UUID) async -> HookReply {
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters.add(continuation, token: token, for: decision)
            }
        } onCancel: {
            Task { await self.detach(token: token, from: decision, requestId: requestId) }
        }
    }

    /// A waiter already resumed by a decision (cancelled just after it) is left alone.
    private func detach(token: UUID, from decision: UUID, requestId: UUID) {
        if let waiter = waiters.remove(token: token, for: decision) {
            waiter.resume(returning: HookReply(verdict: nil, message: nil, requestId: requestId))
            if waiters.count(for: decision) == 0 {
                startGrace(for: decision)
            }
        }
    }

    private func startGrace(for decision: UUID) {
        let period = gracePeriod
        waiters.startGrace(for: decision) { generation in
            Task {
                try? await Task.sleep(for: period)
                self.graceElapsed(for: decision, generation: generation)
            }
        }
    }

    /// No hook re-attached in time: the user answered in the terminal or the session ended.
    private func graceElapsed(for decision: UUID, generation: Int) {
        do {
            guard waiters.takeGrace(for: decision, generation: generation),
                  let record = try store.pendingDecisions().first(where: { $0.id == decision })
            else { return }
            try store.expire(id: decision, at: clock(), reason: Self.expiredReason)
            hooksInProject.remove(decision)
            if let expired = try store.decision(requestId: record.requestId) {
                try emit(.decisionResolved(expired))
                try settle(sessionId: record.sessionId)
            }
        } catch {
            log("host: expiring a decision failed: \(error)")
        }
    }

    /// `input` is Claude's tool input, which an answered question's reply carries back.
    static func reply(for record: DecisionRecord, input: JSONValue? = nil) -> HookReply {
        let requestId = UUID(uuidString: record.requestId)
        switch record.status {
        case .allowed where record.question != nil: return answerReply(for: record, input: input)
        case .allowed: return HookReply(verdict: .allow, message: nil, requestId: requestId)
        case .denied: return HookReply(verdict: .deny, message: record.reason, requestId: requestId)
        case .pending, .expired: return HookReply(verdict: nil, message: nil, requestId: requestId)
        }
    }

    private func notification(_ envelope: HookEnvelope) {
        guard let type = envelope.payload["notification_type"]?.stringValue,
              Self.attentionTypes.contains(type),
              let session = setStatus(of: envelope.sessionId, to: .waitingOnMe)
        else { return }
        notify(.question, session: session)
    }

    /// A phone push that is not attention a session asks for (a new device connected): no
    /// kind switches it off and nothing coalesces it.
    func notifyAlways(headline: String) {
        guard let notifier else { return }
        Task { await notifier.notify(headline: headline) }
    }

    /// The phone push for `kind` in `session`: "<project> …".
    func notify(_ kind: AttentionKind, session: SessionInfo) {
        let project = URL(fileURLWithPath: session.projectPath).lastPathComponent
        notify(kind, sessionId: session.id, headline: AttentionPush.headline(kind, project: project))
    }

    func notify(_ kind: AttentionKind, sessionId: String, headline: String) {
        guard let notifier, pushGate.admit(kind, sessionId: sessionId, at: clock()) else { return }
        Task { await notifier.notify(kind, headline: headline) }
    }

    // MARK: - Client messages

    /// Replies for the requesting client only. Broadcast events reach every client through
    /// its subscription; `hello` is answered by `subscribe(from:)`. `client` is the requesting
    /// connection's outbox, for what comes later than the reply: timeline pushes (a watch
    /// needs it) and supervisor updates.
    public func handle(_ message: ClientMessage, client: ClientOutbox? = nil) async -> [ServerMessage] {
        // A laptop's sensitive requests need a fresh presence proof (`HostEngine+Presence`).
        if let refusal = presenceRefusal(message, client: client) { return [refusal] }
        switch message {
        case .hello:
            return []
        case .ping(let nonce):
            return [.pong(nonce: nonce)]
        case .relayHello:
            // Honoured only as a connection's first line (`ControlServer`), never here.
            return [.error("unexpected relay hello")]
        case .decide(let id, let verdict, let text, _):
            return decideChecked(id: id, verdict: verdict, message: text)
        case .answerQuestion(let id, let answers):
            return answerQuestion(id: id, answers: answers)
        case .startSession(let projectPath, let prompt, let mode, let agent, let model, let effort, let isolation, _):
            // An older client sends no mode (its sessions ask through the rules) and no
            // agent (it starts Claude Code).
            return await startSession(
                NewSession(
                    projectPath: projectPath, prompt: prompt, mode: mode ?? .rules, agent: agent ?? .claude,
                    model: model, effort: effort, isolation: isolation ?? .sameCheckout))
        case .sendText(let sessionId, let raw):
            return await send(raw, to: sessionId, now: false)
        case .sendNow(let sessionId, let raw):
            return await send(raw, to: sessionId, now: true)
        case .interrupt(let sessionId):
            return await withSession(sessionId) { session in try await self.interrupt(session) }
        case .retire(let sessionId):
            return await retire(sessionId)
        case .answerTrustPrompt(let sessionId, let trust, _):
            return await answerTrustPrompt(sessionId, trust: trust)
        case .resumeSession(let sessionId):
            return await resumeInterrupted(sessionId)
        case .listProjects:
            guard let projects = scanProjects() else { return [.error("cannot scan projects")] }
            return [.projects(projects)]
        case .openProject, .closeProject, .refreshProjectSummary, .requestIdeas, .acceptIdea, .dismissIdea,
             .sendThreadMessage, .openSupervisor, .closeSupervisor, .sendSupervisorMessage:
            guard let supervisor else { return [.error("supervisor not available")] }
            return await supervisor.handle(message, client: client)
        case .fetchProjectLogo, .findProjectLogos, .setProjectLogo:
            return await handleLogos(message)
        case .scanLeftovers, .cleanUpLeftovers:
            return await handleHousekeeping(message)
        case .watchTimeline(let sessionId, let after):
            return await watchTimeline(sessionId: sessionId, after: after, client: client?.timelineClient)
        case .unwatchTimeline(let sessionId):
            return await unwatchTimeline(sessionId: sessionId, client: client?.timelineClient)

        case .listAgents, .listConversations, .setSessionModel, .restartSession, .resumeConversation, .beginLogin,
             .submitLoginCode, .cancelLogin, .updateAgent:
            return await handleLifecycle(message)
        case .gitStatus(let target):
            return await gitStatus(target)
        case .previewGitAction(let target, let action):
            return await previewGitAction(target, action)
        case .confirmGitAction(let token):
            return await confirmGitAction(token)

        case .listChanges, .fileDiff, .readFile:
            return await handleReview(message)

        case .watchHealth, .unwatchHealth:
            // Served per connection by `ControlServer` when the host has a `HealthMonitor`.
            return [.error(HealthWatch.unavailable)]
        case .watchPorts, .unwatchPorts, .authorizeForward:
            // Served by the control server's `PortWatcher`, per connection.
            return [.error("ports not available")]

        case .listArtifacts, .pinArtifact, .unpinArtifact, .readArtifactChunk, .prepareArtifactDownload,
             .readDownloadChunk, .releaseArtifactDownload:
            // Downloads and rate limits are per connection; a caller without one shares one.
            return await handle(message, client: client?.id ?? ArtifactService.sharedClient)
        case .beginAttachment, .attachmentChunk, .endAttachment, .cancelAttachment:
            return await attachmentReplies(message, client: client?.id ?? ArtifactService.sharedClient)
        }
    }

    /// The first decision wins. Deciding again, or deciding a decision that expired, returns
    /// the current record to this client only and creates no event.
    func decide(id: UUID, verdict: Verdict, message: String?, by decider: DecidedBy = .user) -> [ServerMessage] {
        do {
            let wasPending = try store.pendingDecisions().contains { $0.id == id }
            let reason = message.map { TextSanitizer.plain($0, maxLength: Self.maxMessageLength) }
            guard let record = try store.resolve(id: id, verdict: verdict, by: decider, reason: reason, at: clock()) else {
                return [.error("unknown decision")]
            }
            // Any hook still attached gets the stored verdict, even when the record was
            // resolved behind the engine's back (another process wrote the store).
            let input = waiters.input(for: id)
            hooksInProject.remove(id)
            for waiter in waiters.removeAll(for: id) {
                waiter.resume(returning: Self.reply(for: record, input: input))
            }
            guard wasPending else { return [.event(seq: lastSeq, .decisionResolved(record))] }
            announceResolution(record)
            return []
        } catch {
            log("host: deciding failed: \(error)")
            return [.error("store failure")]
        }
    }

    /// The decision already took effect, so a failure to announce it is only logged:
    /// clients catch up from their next snapshot.
    func announceResolution(_ record: DecisionRecord) {
        do {
            try emit(.decisionResolved(record))
            try settle(sessionId: record.sessionId)
        } catch {
            log("host: announcing a decision failed (clients catch up on reconnect): \(error)")
        }
    }

    /// What a client asks for in `startSession`, with the defaults of older clients filled in.
    struct NewSession {
        let projectPath: String
        let prompt: String?
        let mode: PermissionMode
        let agent: AgentKind
        let model: String?
        let effort: String?
        let isolation: SessionIsolation
    }

    private func startSession(_ request: NewSession) async -> [ServerMessage] {
        let (agent, mode) = (request.agent, request.mode)
        let launcher: AgentLauncher
        switch agentLauncher(agent) {
        case .success(let found): launcher = found
        case .failure(let error): return [.error(error.message)]
        }
        let choice: LaunchChoice
        switch await launchChoice(for: agent, model: request.model, effort: request.effort) {
        case .success(let checked): choice = checked
        case .failure(let failure): return [.error(failure.message)]
        }
        let prompt: String?
        switch Self.checkPrompt(request.prompt) {
        case .success(let checked): prompt = checked
        case .failure(let error): return [.error(error.message)]
        }
        guard let projects = scanProjects() else { return [.error("cannot scan projects")] }
        // Only a scanned project, matched exactly: never an arbitrary path.
        guard let project = projects.first(where: { $0.path == request.projectPath }) else {
            return [.error("unknown project")]
        }
        let id = UUID().uuidString.lowercased()
        let name = SessionNaming.name(project: project.name, id: id)
        let session = SessionInfo(
            id: id, name: name, projectPath: project.path, status: .working, lastActivity: clock(),
            task: prompt.map { TextSanitizer.plain($0, maxLength: Self.maxTaskLength) },
            agent: agent, permissionMode: mode
        )
        var env = Self.agentEnvironment(launcher)
        env["MC_SESSION_ID"] = id
        env["MC_HOOK_SOCKET"] = paths.hookSocket.path
        env["PATH"] = await cleanedSessionPath()
        do {
            // Claude's conversation has the session's id (`--session-id`); Codex names its own,
            // which its first hook reports (`noteConversation`).
            let conversation = agent == .claude ? id : nil
            let launch = AgentLaunch(sessionId: id, mode: mode, prompt: prompt, choice: choice)
            try writeLaunchSettings(launcher, sessionId: id)
            let inProject = try launchCommand(launcher, launch, directory: project.path)
            // The session exists before its hooks can fire; it is rolled back if tmux fails.
            try store.upsert(session)
            do {
                try emit(.sessionUpdated(session))
                let cwd = try await checkout(for: session, isolation: request.isolation, title: prompt ?? project.name)
                // An agent told its folder (Codex, `--cd`) is told its worktree.
                let command = cwd.path == project.path ? inProject : try launchCommand(launcher, launch, directory: cwd.path)
                // Recorded before the agent starts, so a session interrupted at once resumes
                // where it ran (its worktree, when it has one).
                saveLaunch(LaunchRecord(
                    sessionId: id, agent: agent, conversationId: conversation, model: choice.model, effort: choice.effort,
                    workingDirectory: cwd.path))
                try await tmux.start(
                    name: name,
                    cwd: cwd,
                    env: env,
                    command: command
                )
                watchLaunch(of: session)
                await recordLaunch(of: session, conversationId: conversation, choice: choice)
                await recordReviewStart(of: session)
            } catch {
                // tmux may have created the session before failing: never leave claude running.
                try? await tmux.kill(name: name)
                await git.discardWorktree(of: id)
                try? store.removeSession(id: id)
                try? emit(.sessionRemoved(id: id))
                throw error
            }
            return []
        } catch {
            paths.removeSettings(sessionId: id)
            log("host: starting a session failed: \(error)")
            let worktree = (error as? WorktreeFailure).map { ": " + $0.message } ?? ""
            return [.error("could not start session" + worktree)]
        }
    }

    private func retire(_ sessionId: String) async -> [ServerMessage] {
        await withSession(sessionId) { session in
            do {
                try await self.tmux.kill(name: session.name)
            } catch {
                self.log("host: tmux kill failed (session may already be gone): \(error)")
            }
            try await self.remove(session)
            await self.git.sessionEnded(session.id)
        }
    }

    func remove(_ session: SessionInfo) async throws(StoreFailure) {
        needsTerminal.remove(session.id)
        dialogState.forget(session.id)
        codexHooksSeen.remove(session.id)
        await forgetBackground(of: session.id)
        forgetLifecycle(of: session.id)
        lastSeen[session.id] = nil
        do {
            try store.removeSession(id: session.id)
            // Before clients hear of the removal: no timeline push follows it.
            await timeline?.remove(sessionId: session.id)
            paths.removeSettings(sessionId: session.id)
            endedSessions.remove(session.id)
            reviewStarts.remove(session.id)
            await removeAttachments(of: session.id)
            try emit(.sessionRemoved(id: session.id))
        } catch {
            throw StoreFailure()
        }
    }

    struct StoreFailure: Error {}

    /// Runs `body` for a known session; tmux errors become "tmux failed".
    func withSession(
        _ id: String,
        _ body: (SessionInfo) async throws -> Void
    ) async -> [ServerMessage] {
        let found: SessionInfo?
        do {
            found = try session(id)
        } catch {
            return [.error("store failure")]
        }
        guard let found else { return [.error("unknown session")] }
        do {
            try await body(found)
            return []
        } catch is StoreFailure {
            return [.error("store failure")]
        } catch {
            log("host: tmux failed: \(error)")
            return [.error("tmux failed")]
        }
    }

    // MARK: - Sessions

    func session(_ id: String) throws -> SessionInfo? {
        try store.sessions().first { $0.id == id }
    }

    /// The session, after moving it to `status`; `nil` for an unknown session or a store error.
    func setStatus(of sessionId: String, to status: SessionStatus) -> SessionInfo? {
        do {
            guard let session = try session(sessionId) else { return nil }
            try transition(session, to: status)
            return session
        } catch {
            log("host: updating a session failed: \(error)")
            return nil
        }
    }

    func transition(_ session: SessionInfo, to status: SessionStatus) throws {
        guard session.status != status else { return }
        let updated = session.with(status: status, lastActivity: clock())
        try store.upsert(updated)
        try emit(.sessionUpdated(updated))
    }

    /// A session waiting on the user goes back to working once nothing of it is pending.
    private func settle(sessionId: String) throws {
        guard try !store.pendingDecisions().contains(where: { $0.sessionId == sessionId }),
              let session = try session(sessionId), session.status == .waitingOnMe
        else { return }
        try transition(session, to: .working)
    }

    // MARK: - Events

    /// A snapshot first, then live events. Every subscription starts from a snapshot, so
    /// `cursor` is not needed to catch up: nothing pending is lost and nothing resolved repeats.
    /// `remote` marks a client that reached the host through `mc-relay` (a laptop over ssh),
    /// as opposed to the Studio's own window.
    public func subscribe(from cursor: Int64?, remote: Bool = false) async -> AsyncStream<ServerMessage> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: ServerMessage.self, bufferingPolicy: .bufferingOldest(Self.subscriberBuffer))
        do {
            continuation.yield(try snapshot())
            // The limits are host state, not in the snapshot: a new subscriber gets them at once.
            if let usage {
                continuation.yield(.event(seq: lastSeq, .usage(usage)))
            }
            for message in lifecycleGreeting() { continuation.yield(message) }
            let id = UUID()
            subscribers[id] = continuation
            if remote { remoteSubscribers.insert(id) }
            continuation.onTermination = { _ in
                Task { await self.unsubscribe(id) }
            }
            // Nor is the supervisor's budget: Settings shows it without a project open.
            if let supervisor {
                continuation.yield(.supervisorBudget(await supervisor.budgetSnapshot()))
            }
        } catch {
            log("host: building a snapshot failed: \(error)")
            continuation.finish()
        }
        return stream
    }

    /// At most once a minute the snapshot is also stored, then old events are pruned, so
    /// the event log stays bounded and always starts from a usable snapshot.
    private func snapshot() throws -> ServerMessage {
        let pending = Array(try store.pendingDecisions().prefix(Self.maxSnapshotPending))
        // "Decided for you" shows no detail, so resolved records travel without it: their
        // details must never push pending ones over the line cap (which would shorten them).
        let resolved = try store.recentResolved(limit: Self.maxSnapshotResolved).map { $0.withDetail("") }
        let event = HostEvent.snapshot(sessions: try store.sessions().map(flagged), pending: pending, resolved: resolved)
        let now = clock()
        if let last = lastSnapshotAt, now.timeIntervalSince(last) < Self.snapshotInterval {
            return .event(seq: lastSeq, event)
        }
        lastSeq = try store.append(event)
        lastSnapshotAt = now
        try store.pruneEvents(keepLast: eventsKept)
        return .event(seq: lastSeq, event)
    }

    private func unsubscribe(_ id: UUID) {
        subscribers[id] = nil
        remoteSubscribers.remove(id)
    }

    func emit(_ raw: HostEvent) throws {
        let event: HostEvent
        if case .sessionUpdated(let session) = raw {
            event = .sessionUpdated(flagged(session))
        } else {
            event = raw
        }
        lastSeq = try store.append(event)
        broadcast(.event(seq: lastSeq, event))
    }

    /// Sends `message` to every subscriber; one that has fallen too far behind is dropped.
    func broadcast(_ message: ServerMessage) {
        for (id, continuation) in subscribers {
            if case .enqueued = continuation.yield(message) { continue }
            subscribers[id] = nil
            remoteSubscribers.remove(id)
            continuation.finish()
        }
    }

    // MARK: - Test hooks

    var subscriberCount: Int { subscribers.count }

    func waiterCount(for decision: UUID) -> Int {
        waiters.count(for: decision)
    }
}

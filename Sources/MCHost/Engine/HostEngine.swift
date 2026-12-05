import Foundation
import MCCore
import MCProtocol

/// The host's brain: sessions and the agents that run them, pending decisions and the
/// user's answers, projects, ntfy and the event stream clients subscribe to.
///
/// Each session's agent is driven through an `AgentSession` (`HostEngine+Drive`): the
/// registry holds the live ones, and a pump per session turns the driver's events into
/// session updates, timeline items and decisions (`HostEngine+DriveEvents`).
///
/// Fail safe: any error in the decision path leaves a request unanswered or denies it.
/// Only the rules engine's `.allow` or an explicit user decision ever allows.
public actor HostEngine {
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
    static let expiredReason = "session ended"
    static let unannouncedReason = "host could not announce the decision"
    /// `DecisionRecord.ruleReason` when no rule covers the request.
    public static let undecidedReason = DecisionRecord.undecidedRuleReason
    /// Snapshots carry at most this many resolved decisions, the newest first.
    public static let maxSnapshotResolved = 50

    let store: Store
    let rules: RuleEngine
    let tmux: TmuxController
    var notifier: NtfyNotifier?
    /// "Approve from phone" while it is on (`HostEngine+Phone`).
    var phone: PhoneApprovals?
    let paths: HostPaths
    private(set) var config: HostConfig
    let clock: @Sendable () -> Date
    let eventsKept: Int
    let log: @Sendable (String) -> Void
    /// The `PATH` new sessions get (the login shell's); nil leaves tmux's own.
    let sessionPath: @Sendable () async -> String?
    /// Serves session conversations; `nil` answers timeline requests with an error.
    let timeline: TimelineService?
    /// The project-page supervisor; `nil` answers its messages with an error.
    let supervisor: SupervisorService?

    var subscribers: [UUID: AsyncStream<ServerMessage>.Continuation] = [:]
    var lastSeq: Int64 = 0
    var lastSnapshotAt: Date?
    /// The subscribers that connected through `mc-relay`: someone is at a laptop.
    var remoteSubscribers: Set<UUID> = []
    /// How many remote clients are connected. The Studio's own window does not count:
    /// it is open whether or not anyone sits at it.
    var remoteClientCount: Int { remoteSubscribers.count }
    /// Claude's subscription limits as a session last reported them, shared by every session.
    var usage: SubscriptionUsage?

    /// Session worktrees and the Git panel (`HostEngine+Git`).
    let git: GitService
    /// Computes a session's changes for the review (`HostEngine+Review`).
    let review: ChangeReview
    /// Where the review's file text is read: never on this actor.
    var reviewReads = BlockingReads(label: "MCHost.review-reads")
    /// Agents, sign-in, restarts and updates (Lifecycle/); nil refuses those requests.
    let lifecycle: AgentLifecycle?
    var lifecycleRuntime = LifecycleRuntime()
    /// Coalesces the phone pushes that are not approvals.
    var pushGate = PushGate()
    /// How many devices never seen before may be recorded (`HostEngine+Clients`).
    var newDevices = NewDeviceLimiter()
    /// Checks laptops' presence proofs and remembers the ones used, in the store too, so a
    /// restart forgets none (`HostEngine+Presence`).
    var presence: PresenceGate
    /// Session artifacts (`HostEngine+Artifacts`).
    var artifacts: ArtifactService
    /// Composer attachments (`HostEngine+Attachments`), made on first use.
    var attachments: AttachmentService?
    /// Each session's background work as its agent last reported it (`HostEngine+DriveEvents`);
    /// absent means none.
    var backgroundTasks: [String: [BackgroundTaskInfo]] = [:]
    /// The live agents: at most one driver per session (`HostEngine+Drive`).
    var registry = SessionRegistry()
    /// Makes transports and drivers: the real ones in the app, scripted ones in tests.
    let runtime: AgentRuntime
    /// The requests live agents wait on, by the decision each is shown as.
    var pending = PendingApprovals()
    /// Each agent's subscription windows as a session of it or a usage probe last reported them.
    var limits: [AgentKind: AgentLimits] = [:]
    /// Who reads every agent's windows, what they heard, early resets and the usage probes
    /// (`HostEngine+Usage`, `HostEngine+UsageProbe`).
    var usageState = UsageState()
    /// The folder-trust probes, one at a time (`HostEngine+FolderTrust`).
    var trustQueue = TrustProbeQueue()
    /// What the engine keeps per driven session besides its driver (`HostEngine+Drive`).
    var drive = DriveState()
    /// What the composer, the commands and the catalogs keep (`HostEngine+Compose`).
    var compose = ComposeState()
    /// Terminal hand-offs under way, and what each terminal window ran (`HostEngine+Handoff`).
    var handoffs = HandoffState()
    /// Agents that run without the engine: old terminal sessions, and agents it cannot take
    /// over (`HostEngine+Lingering`).
    var lingering = LingeringState()
    /// The environment agents are started from, before it is scrubbed (`launchSpec`).
    let agentEnvironment: @Sendable () -> [String: String]
    /// Reads and kills the processes an earlier run left behind (`OrphanReaper`).
    let orphanProbe: OrphanReaper.Probe
    /// The id of a new session, which is also a new Claude conversation's: a lowercase UUID.
    let newSessionId: @Sendable () -> String
    /// AI leftovers on the Studio's disk (`HostEngine+Housekeeping`).
    var housekeeping = HousekeepingState()
    /// The home folder `~` in project sources means: the home the host was given, else
    /// `noHome`. Never looked up here.
    var projectHome: String
    /// The home of an engine built without one: an empty folder nobody can write to.
    static let noHome = "/var/empty"
    /// The home folder the agents keep their conversations under (`~/.claude`, `~/.codex`),
    /// as the host was given it. `nil`: none is read (an engine built without one).
    let agentHome: String?
    /// Runs the doctor's hook tests (`HostEngine+Messages.hookTestRunner`). No default: the
    /// composition root passes the real one, tests a fake.
    let hookProcesses: any HookProcessRunning
    /// MCP server management through the agents' CLIs, on `hookProcesses` (`HostEngine+Mcp`).
    let mcpConfig: McpConfigService
    /// How often, and how many times, a session is asked for its servers after it handed out
    /// an MCP sign-in page (`watchMcpSignIn`). Tests shorten it.
    var mcpSignInWatch = McpSignInWatch.standard
    /// The sign-ins being followed, as "session|server" (`watchMcpSignIn`).
    var mcpWatches: Set<String> = []
    /// Each agent and project's last list and the read under way (`listMcpServers`).
    var mcpLists = McpListCache()
    /// Project logos (`HostEngine+Logos`).
    lazy var logos = ProjectLogoStore(directory: paths.logosDir)

    /// `gitTools` is the host's git: what the git service, the change review and the
    /// artifact lister run when `git` or `review` is not given. It has no default, nor has
    /// `hookProcesses`, what runs a doctor's hook test.
    public init(
        store: Store,
        rules: RuleEngine,
        tmux: TmuxController,
        notifier: NtfyNotifier?,
        paths: HostPaths,
        config: HostConfig,
        clock: @escaping @Sendable () -> Date,
        eventsKept: Int = HostEngine.defaultEventsKept,
        log: @escaping @Sendable (String) -> Void = { _ in },
        sessionPath: @escaping @Sendable () async -> String? = { nil },
        timeline: TimelineService? = nil,
        supervisor: SupervisorService? = nil,
        gitTools: GitTools,
        hookProcesses: any HookProcessRunning,
        lifecycle: AgentLifecycle? = nil,
        git: GitService? = nil,
        review: ChangeReview? = nil,
        home: String? = nil,
        runtime: AgentRuntime = .unavailable,
        agentEnvironment: @escaping @Sendable () -> [String: String],
        orphanProbe: OrphanReaper.Probe = .none,
        newSessionId: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() }
    ) {
        self.lifecycle = lifecycle
        self.hookProcesses = hookProcesses
        self.mcpConfig = McpConfigService(runner: hookProcesses, clock: clock, log: log)
        self.review = review ?? ChangeReview(tools: gitTools)
        self.agentHome = home
        self.projectHome = home ?? Self.noHome
        self.artifacts = ArtifactService(.live(home: home ?? Self.noHome, git: gitTools))
        self.runtime = runtime
        self.agentEnvironment = agentEnvironment
        self.orphanProbe = orphanProbe
        self.newSessionId = newSessionId
        self.git = git ?? GitService(hostRoot: paths.root, tools: gitTools, clock: clock, log: log)
        self.sessionPath = sessionPath
        self.timeline = timeline
        self.supervisor = supervisor
        self.store = store
        self.presence = .kept(in: store)
        self.rules = rules
        self.tmux = tmux
        self.notifier = notifier
        self.paths = paths
        self.config = config
        self.clock = clock
        self.eventsKept = eventsKept
        self.log = log
    }

    /// Applies edited settings while running: the project roots, ntfy and the supervisor's
    /// limits. The `claude`, `codex` and `tmux` executables stay as they were at start.
    /// Every client then hears the supervisor's budget again: it also changes when only
    /// the stored API key did.
    public func reconfigure(_ edited: HostConfig, notifier: NtfyNotifier?) async {
        let sourcesChanged = edited.projectSources != config.projectSources
        config.setProjectSources(edited.projectSources)
        // A file from before explicit projects (a migration whose write failed) migrates again.
        config.explicitProjects = edited.explicitProjects
        config.ntfy = edited.ntfy
        config.supervisor = edited.supervisor
        config.housekeeping = edited.housekeeping
        config.defaultAgent = edited.defaultAgent
        config.claudeDefaults = edited.claudeDefaults
        config.codexDefaults = edited.codexDefaults
        self.notifier = notifier
        if sourcesChanged { announceSources() }
        guard let supervisor else { return }
        await supervisor.reconfigure(budget: SupervisorBudgetConfig(edited.supervisor))
        broadcast(.supervisorBudget(await supervisor.budgetSnapshot()))
    }

    /// Applies project sources already written to the config file, or migrated
    /// (`HostEngine+ProjectSources`, `HostEngine+ProjectMigration`): explicit projects from now on.
    func useProjectSources(_ sources: [ProjectSource]) {
        config.setProjectSources(sources)
        config.explicitProjects = true
    }

    /// Applies the MCP servers turned off in Octopod, already written to the config file
    /// (`HostEngine+McpOff`).
    func useMcpOff(_ names: Set<String>, for agent: AgentKind) {
        config = config.settingMcpOff(names, for: agent)
    }

    /// The projects under the configured roots (`nil` when they cannot be scanned): the
    /// only ones a session can start in or the supervisor can open.
    public func knownProjects() -> [ProjectInfo]? {
        scanProjects()
    }

    /// The supervisor's switch and limits as last loaded (they change on `reconfigure`).
    public var supervisorConfig: SupervisorConfig { config.supervisor }

    /// Runs before any client can start a session. Finds the agents that outlived the last
    /// run under their brokers and re-attaches to them, collects what dead brokers left,
    /// kills the agents a crashed run left without one, and marks every other session whose
    /// turn that run cut short as interrupted (`reattachSessions`). No agent is started
    /// here; a cold session's agent starts on its first input or a resume
    /// (`ensureRunning`). Then the housekeeping: worktrees nobody owns, what the terminal
    /// engine of earlier builds left in the data folder (`removeOldEngineFiles`), old
    /// attachments and old resolved decisions.
    public func start(after cause: RestartCause = .clean) async throws {
        // Nothing is resumed until the old terminals were listed once (`HostEngine+Lingering`).
        lingering.checked = false
        // Before anything is sent in this run: what the last run never heard back on is dropped.
        settleSentInputs()
        await tmux.relock()
        try await reattachSessions(after: cause)
        // After the brokers: the stored sessions' names are final, and so is what holds a
        // conversation. Then the TUIs a build from before structured sessions left in tmux.
        await listLingeringTerminals()
        await sweepWorktrees()
        removeOldEngineFiles()
        await sweepAttachmentsIfDue()
        pruneDecisions()
    }

    // MARK: - Test hooks

    var subscriberCount: Int { subscribers.count }

    func useProjectHome(_ home: String) {
        projectHome = home
    }
}

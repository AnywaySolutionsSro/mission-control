import Foundation
import MCCore
import MCHost
import MCProtocol

public enum HostRuntimeError: Error, Equatable, Sendable {
    /// Another Octopod already hosts from this folder; nothing was touched.
    case alreadyRunning
    /// Starting failed; the message is safe to show.
    case failed(String)

    public var message: String {
        switch self {
        case .alreadyRunning: "Octopod is already hosting on this Mac."
        case .failed(let message): message
        }
    }
}

/// The host inside the app (roles `host` and `both`): the engine, which drives each
/// session's agent as a process of its own, and its control socket for the UI (and the
/// laptop, through ssh). Only a Unix socket in the 0700 host folder; nothing listens on TCP.
@MainActor
public final class HostRuntime {
    public let paths: HostPaths
    /// The folder holding `mc-relay` and `octopod-agentd` (the executable's folder).
    private let helpers: URL?
    private let tmuxServer: String
    private let home: String
    private let runner: any ProcessRunning
    private let updateRunner: any ProcessRunning
    private let git: GitTools
    /// What runs the doctor's hook tests (`SpawnedHookProcess` in the app).
    private let hookProcesses: any HookProcessRunning
    /// Runs the port scanner's `ps` and `lsof` (`PortScanner.timeout`, `outputLimit`).
    private let portRunner: any ProcessRunning
    private let http: any HTTPPosting
    private let replies: any NtfyStreaming
    private let secrets: any PhoneSecretStoring
    private let loginItem: LoginItem?
    private let log: @Sendable (String) -> Void
    private let loginPath: LoginShellPath?
    private let keys: any APIKeyProvider
    private let powerAssertions: any PowerAssertions
    private let bootTime: @Sendable () -> Date?
    private let agentRuntime: AgentRuntime
    private let orphanProbe: OrphanReaper.Probe
    let runsInitiative: Bool
    private var servers: (control: ControlServer, lock: HostLock, engine: HostEngine)?
    /// Stopping the agents after the last `stop()`; `sessionsStopped()` waits for it.
    private var sessionShutdown: Task<Void, Never>?
    /// The supervisor made at the last `start()`, whose initiative checks `stop()` ends.
    private(set) var supervisor: SupervisorService?
    /// Reconciles sessions with tmux and prunes old decisions while the host runs.
    private var maintenance: Task<Void, Never>?
    /// Keeps the Studio awake while sessions run (`KeepAwake`), following the engine.
    public private(set) var keepAwake: KeepAwake?
    private var awakeFollower: Task<Void, Never>?
    /// The auto-resume started at the last `start()`, if enabled.
    private(set) var autoResume: Task<Int, Never>?

    /// `helpers` is the folder where `mc-relay` and `octopod-agentd` are looked for; nil
    /// installs no relay and runs agents as the app's own processes. `tmuxServer`
    /// is the app's own server except in headless e2e runs. `loginPath` reads the PATH
    /// sessions get, in the background from `start()`; nil leaves tmux's own. `keys` is
    /// where the supervisor reads its API key: none unless given, so only the app's own
    /// host (`standard`) ever reads the Keychain. `runsInitiative` lets the supervisor run its
    /// initiative checks (brew, npm, pnpm, pip, softwareupdate) in `<root>/initiative`; off
    /// unless asked, so no test or e2e run starts them.
    ///
    /// Nothing here has a default that reaches the real system: the tmux server, the home,
    /// the process runners, git (`GitTools`, which the engine, its reviews and artifacts,
    /// and the supervisor all run), what runs a doctor's hook test, the network, the Keychain, the login shell, power assertions,
    /// the agent runtime and the process probe are all named by the caller. The app's own
    /// values are put together in one place, the app's entry point; a test names fakes.
    public init(
        paths: HostPaths,
        helpers: URL?,
        tmuxServer: String,
        home: String,
        runner: any ProcessRunning,
        updateRunner: any ProcessRunning,
        git: GitTools,
        hookProcesses: any HookProcessRunning,
        portRunner: any ProcessRunning,
        http: any HTTPPosting,
        replies: any NtfyStreaming,
        secrets: any PhoneSecretStoring,
        loginItem: LoginItem?,
        loginPath: LoginShellPath?,
        keys: any APIKeyProvider,
        powerAssertions: any PowerAssertions,
        bootTime: @escaping @Sendable () -> Date?,
        agentRuntime: AgentRuntime,
        orphanProbe: OrphanReaper.Probe,
        runsInitiative: Bool = false,
        log: (@Sendable (String) -> Void)? = nil
    ) {
        self.agentRuntime = agentRuntime
        self.orphanProbe = orphanProbe
        self.runsInitiative = runsInitiative
        self.keys = keys
        self.powerAssertions = powerAssertions
        self.bootTime = bootTime
        self.loginPath = loginPath
        self.paths = paths
        self.helpers = helpers
        self.tmuxServer = tmuxServer
        self.home = home
        self.runner = runner
        self.updateRunner = updateRunner
        self.git = git
        self.hookProcesses = hookProcesses
        self.portRunner = portRunner
        self.http = http
        self.replies = replies
        self.secrets = secrets
        self.loginItem = loginItem
        // By default the unified log and the host's own rotating file under its folder.
        self.log = log ?? AppLog.host(writingTo: paths.logsDir)
    }

    /// The running engine; nil while the host is stopped.
    var runningEngine: HostEngine? { servers?.engine }

    public var controlSocketPath: String { paths.controlSocket.path }

    /// The initiative checks' working folder, under the host's folder.
    static let initiativeFolder = "initiative"

    /// The folder of the helper programs, `mc-relay` and `octopod-agentd`: the executable's
    /// folder (`Contents/MacOS` in the bundle, the build products folder under `swift run`).
    /// Nil when the executable is not known.
    public static func helperFolder(executable: URL?) -> URL? {
        executable?.deletingLastPathComponent()
    }

    /// Prepares the folder and claims it (`HostLock`) before anything else: a second
    /// instance stops there, before opening the store or touching tmux. Then installs
    /// `mc-relay` in the folder, loads (or creates) the config, starts the engine (telling it
    /// whether the Studio or the host restarted under its sessions) and its socket, keeps
    /// the Studio awake while sessions run, resumes interrupted sessions when that is on,
    /// and registers the login item (unless the relaunch agent starts the app instead).
    /// Does nothing when already running.
    public func start() async throws(HostRuntimeError) {
        guard servers == nil else { return }
        // A stop that is still ending the last run's agents finishes first: two hosts never
        // drive one session.
        await sessionShutdown?.value
        sessionShutdown = nil
        let resilience: ResilienceConfig
        do {
            try paths.prepare()
            let lock = try HostLock.acquire(at: paths.lock)
            resilience = ResilienceConfig.load(from: paths.resilienceConfig)
            let marker = RunMarker(url: paths.runMarker, bootTime: bootTime)
            if let helpers { installRelay(from: helpers) }
            let (engine, config) = try makeEngine()
            let cause = marker.previousCause()
            try await engine.start(after: cause)
            await engine.setPhone(makePhone(config))
            let health = HealthMonitor.forHost(engine: engine, runner: runner, home: home)
            let control = try ControlServer(
                engine: engine, path: paths.controlSocket.path, health: health,
                ports: engine.makePortWatcher(runner: portRunner),
                relay: .executable(at: paths.installedRelay))
            try control.start()
            servers = (control, lock, engine)
            try marker.markRunning()
            await engine.configureHousekeeping(home: home)
            maintenance = Task { await engine.maintain() }
            startResilience(engine, resilience)
            log("host: started (previous run: \(cause.rawValue))")
        } catch HostLockError.alreadyRunning {
            log("host: another instance holds \(paths.lock.path); not starting")
            throw .alreadyRunning
        } catch {
            log("host: start failed: \(error)")
            throw .failed(Self.describe(error))
        }
        if resilience.relaunchAfterCrash {
            loginItem?.disable()
        } else {
            loginItem?.enable()
        }
    }

    private func startResilience(_ engine: HostEngine, _ config: ResilienceConfig) {
        let keepAwake = KeepAwake(assertions: powerAssertions, enabled: config.keepAwake, log: log)
        self.keepAwake = keepAwake
        awakeFollower = Task {
            while !Task.isCancelled {
                await keepAwake.follow(await engine.subscribe(from: nil))
                try? await Task.sleep(for: .seconds(1))
            }
        }
        let log = log
        autoResume = config.autoResume ? Task { await SessionRecovery.resumeAll(using: engine, log: log) } : nil
    }

    /// Turns keeping the Studio awake on or off while running.
    public func setKeepAwake(_ enabled: Bool) async {
        await keepAwake?.setEnabled(enabled)
    }

    /// The remote-access readiness checklist, read with this host's process runner.
    public func checkReadiness() async -> [ReadinessItem] {
        await ReadinessProbe(runner: runner).run()
    }

    /// The file the app's tmux server is locked down with (`TmuxLockdown`): rewritten on
    /// every start. If it cannot be written, sessions still start, on tmux's own bindings.
    private func installTmuxConfig() -> URL? {
        do {
            try paths.installTmuxConfig()
            return paths.tmuxConfig
        } catch {
            log("host: could not write \(paths.tmuxConfig.path) (\(error)); tmux runs with its default key bindings")
            return nil
        }
    }

    /// `mc-relay` ships in the helper folder. The host folder's copy is the one the app key's
    /// `authorized_keys` line names. When it cannot be installed, the old copy is removed, so
    /// the app's key reaches nothing rather than an older relay (fail closed).
    private func installRelay(from helpers: URL) {
        switch paths.installRelayFailingClosed(from: helpers.appendingPathComponent("mc-relay")) {
        case .installed:
            log("host: installed mc-relay at \(paths.installedRelay.path)")
        case .unchanged:
            break
        case .removedStale(let reason):
            log("host: SECURITY: could not install mc-relay (\(reason)); removed the old copy, so the app's SSH key reaches nothing until it is installed")
        case .failed(let reason):
            log("host: SECURITY: could not install mc-relay (\(reason)) and could not remove what is at \(paths.installedRelay.path); the app's SSH key must not be used")
        }
    }

    /// What the running host's supervisor is shown of a project's conversations; nothing
    /// while the host is stopped.
    func supervisorExcerpts(projectPath: String) async -> [String] {
        await servers?.engine.supervisorExcerpts(projectPath: projectPath) ?? []
    }

    /// A session's messages as the running host's supervisor tools read them; nothing while
    /// the host is stopped.
    func supervisorReads(sessionId: String) async -> [String] {
        await servers?.engine.supervisorReads(sessionId: sessionId) ?? []
    }

    /// The devices that have connected through `mc-relay`; empty while the host is stopped.
    public func clients() async -> [ClientDevice] {
        await servers?.engine.clients() ?? []
    }

    /// The engine and the config it was made from (phone approvals and the health monitor
    /// read it).
    private func makeEngine() throws -> (HostEngine, HostConfig) {
        let config = try HostConfig.loadOrCreate(at: paths.config, home: home)
        // Read once, in the background: the first session waits for it, startup does not.
        let log = log
        let pathTask = loginPath.map { probe in Task { await probe.resolve(log: log) } }
        let searchPath: @Sendable () async -> String? = { await pathTask?.value }
        let store = try Store(path: paths.database.path)
        // The supervisor opens only projects the engine knows, and the engine hands it the
        // clients' messages: each refers to the other, the supervisor weakly.
        let link = EngineLink()
        // The engine once it exists, for the supervisor's reads and its grants.
        let currentEngine: @Sendable () -> HostEngine? = { link.engine }
        let supervisor = SupervisorService(
            store: store,
            keys: keys,
            budget: SupervisorBudgetConfig(config.supervisor),
            // No engine (it is gone) and a failed scan both read as "cannot list projects".
            projects: { (await link.engine?.knownProjects()).flatMap { $0 } },
            // What its sessions recently said, through the timeline service (bounded,
            // cleaned and fenced before it reaches the model).
            timeline: { await link.excerpts(projectPath: $0) },
            // The app's read tools (usage, git, artifacts, a session's messages): reads only.
            // Health and ports run `ps`, `sysctl`, `vm_stat` and `lsof` through the port runner.
            app: .reading(currentEngine, studio: SupervisorStudioSources(runner: portRunner)),
            runner: runner,
            git: git,
            log: log,
            initiativeFolder: runsInitiative ? paths.root.appendingPathComponent(Self.initiativeFolder) : nil,
            // The doctor reads the agents' config below it; this runtime's own home, never looked up again.
            home: home,
            // What a standing grant covers is sent through the engine's own checks (`performGranted`).
            grants: .engine(currentEngine)
        )
        self.supervisor = supervisor
        let engine = HostEngine(
            store: store,
            rules: RuleEngine(home: home),
            tmux: TmuxController(
                runner: runner, tmux: URL(fileURLWithPath: config.tmuxPath), server: tmuxServer,
                appEnvironment: ProcessInfo.processInfo.environment, scrubsServerEnvironment: true,
                lockedConfig: installTmuxConfig(), socket: .system),
            notifier: makeNotifier(config),
            paths: paths,
            config: config,
            clock: { Date() },
            log: log,
            sessionPath: searchPath,
            timeline: TimelineService(log: log),
            supervisor: supervisor,
            gitTools: git,
            hookProcesses: hookProcesses,
            lifecycle: .standard(
                runner: runner, updateRunner: updateRunner, claudePath: config.claudePath, codexPath: config.codexPath,
                home: home, searchPath: searchPath),
            home: home,
            runtime: Self.prepared(agentRuntime, dataRoot: paths.root, helpers: helpers, build: Self.appBuild, log: log),
            // The agents start from the app's own environment, scrubbed (`AgentEnvironment`).
            agentEnvironment: { ProcessInfo.processInfo.environment },
            orphanProbe: orphanProbe
        )
        link.engine = engine
        return (engine, config)
    }

    /// The app's build, which names its broker program's installed copy.
    public static var appBuild: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "dev"
    }

    /// The runtime the engine gets. One with brokers needs the broker program
    /// (`octopod-agentd`, in the helper folder) installed into `<root>/bin` before it launches
    /// one; when it is missing or cannot be installed, new agents run as the app's own
    /// processes, and the log says so. The brokers that run are still scanned, attached,
    /// drained and reaped by identity: nothing that runs under a broker is killed for it.
    /// A runtime without brokers is used as it is.
    static func prepared(
        _ runtime: AgentRuntime, dataRoot: URL, helpers: URL?, build: String, log: @Sendable (String) -> Void
    ) -> AgentRuntime {
        guard runtime.broker != nil else { return runtime }
        var direct = runtime
        direct.broker?.launches = false
        guard let bundled = helpers?.appendingPathComponent(BrokerArguments.program) else {
            log("host: no broker program; agents run as the app's own processes")
            return direct
        }
        do {
            try BrokerLauncher(paths: BrokerPaths(dataRoot: dataRoot)).install(bundled: bundled, build: build)
            return runtime
        } catch {
            log("host: could not install the broker program (\(error)); agents run as the app's own processes")
            return direct
        }
    }

    /// "Approve from phone" when the config turns it on and its Keychain secret is usable.
    private func makePhone(_ config: HostConfig) -> PhoneApprovals? {
        PhoneApprovals.make(config: config, http: http, stream: replies, secrets: secrets, log: log)
    }

    /// Sends the test push and waits for its button to come back verified.
    public func testPhone() async -> PhoneApprovals.TestOutcome {
        await servers?.engine.testPhone() ?? .unavailable
    }

    private func makeNotifier(_ config: HostConfig) -> NtfyNotifier? {
        config.ntfy.enabled ? NtfyNotifier(config: config.ntfy, http: http, log: log) : nil
    }

    /// Re-reads the config file and applies its project roots, ntfy settings and supervisor
    /// limits to the running engine. False when the host is not running or the file does not load.
    public func reloadConfig() async -> Bool {
        guard let engine = servers?.engine else { return false }
        do {
            let config = try HostConfig.load(from: paths.config, home: home)
            await engine.reconfigure(config, notifier: makeNotifier(config))
            await engine.setPhone(makePhone(config))
            return true
        } catch {
            log("host: config reload failed: \(error)")
            return false
        }
    }

    /// Returns once the agents that the last `stop()` began stopping have stopped, or the
    /// engine's limit has passed. A caller that exits the process waits for it.
    public func sessionsStopped() async {
        await sessionShutdown?.value
    }

    /// Stops every session's agent and waits for it (at most the engine's limit). The app
    /// calls it before it quits, while it can still wait; `stop()` then finds it done.
    public func stopSessions() async {
        beginSessionShutdown()
        await sessionShutdown?.value
    }

    private func beginSessionShutdown() {
        guard sessionShutdown == nil, let engine = servers?.engine else { return }
        sessionShutdown = Task { await engine.shutdownSessions() }
    }

    /// Stops maintenance and keeping awake, closes the socket and removes its file, marks
    /// the run as cleanly ended, and begins letting go of every session's agent
    /// (`HostEngine.shutdownSessions`: an agent under a broker is detached and runs on, any
    /// other is stopped; `sessionsStopped()` waits for it).
    public func stop() {
        if servers != nil {
            do {
                try RunMarker(url: paths.runMarker, bootTime: bootTime).markClean()
            } catch {
                log("host: could not record the clean quit: \(error)")
            }
            log("host: stopped")
        }
        maintenance?.cancel()
        maintenance = nil
        supervisor?.stopInitiative()
        awakeFollower?.cancel()
        awakeFollower = nil
        let keepAwake = keepAwake
        Task { await keepAwake?.setBusy(false) }
        servers?.control.stop()
        beginSessionShutdown()
        if let engine = servers?.engine {
            Task { await engine.setPhone(nil) }
        }
        servers = nil
    }

    static func describe(_ error: any Error) -> String {
        switch error {
        case HostConfigError.executableNotFound(let name):
            "\(name) isn’t installed on this Mac."
        case is HostPathsError:
            "Its folder must be a private (0700) directory owned by you."
        default:
            "See Console (Octopod › host) for details."
        }
    }
}

/// The engine, for the supervisor's project list. Weak: the engine owns the supervisor.
private final class EngineLink: @unchecked Sendable {
    private let lock = NSLock()
    private weak var linked: HostEngine?

    var engine: HostEngine? {
        get { lock.withLock { linked } }
        set { lock.withLock { linked = newValue } }
    }

    /// Recent conversation excerpts of a project's sessions; none once the engine is gone.
    func excerpts(projectPath: String) async -> [String] {
        Array([await engine?.timelineExcerpts(projectPath: projectPath)].compactMap { $0 }.joined())
    }
}

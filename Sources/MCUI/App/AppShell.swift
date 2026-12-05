import AppKit
import Foundation
import MCClient
import MCHost
import MCProtocol
import MCUpdate
import Observation
import ServiceManagement

/// Everything the shell takes from the machine, so tests can provide their own.
@MainActor
public struct AppEnvironment {
    public var store: RoleStore
    public var options: Result<LaunchOptions, LaunchOptionsError>
    public var executable: URL?
    public var launcher: any ProcessLauncher
    public var notificationCenter: (any UserNotificationCentering)?
    public var loginService: (any LoginItemService)?
    public var isAppActive: @MainActor () -> Bool
    public var activateApp: @MainActor () -> Void
    /// Builds the host from its folder, the helper folder (`HostRuntime.helperFolder`) and
    /// the login item.
    public var makeRuntime: @MainActor (HostPaths, URL?, LoginItem?) -> HostRuntime
    /// Where app lifecycle notifications (`willTerminate`) are observed.
    public var appEvents: NotificationCenter
    public var log: @MainActor (String) -> Void
    /// Makes the self-updater, given the pending-decisions notice for its prompt; nil when
    /// updates are off (tests, development builds).
    public var makeUpdater: @MainActor (@escaping @MainActor () -> String?) -> (any Updater)?
    /// "Octopod 1.00.00", shown in the role picker.
    public var versionLabel: String
    /// Where "Keep sidebar open" is saved.
    public var sidebarPreferences: SidebarPreferences
    /// Where the New session panel's permission mode is remembered.
    public var sessionDefaults: SessionDefaults
    /// Sets the whole app's appearance (`NSApp.appearance`); tests record it instead.
    public var applyAppearance: @MainActor (AppearanceChoice) -> Void
    /// The installed fixed-pitch font families, for the terminal font setting.
    public var fontFamilies: @MainActor () -> [String]
    /// The home directory, for showing project folders as `~/…`.
    public var home: String
    /// Where the supervisor's API key is kept (the Keychain; tests give a fake).
    public var apiKeys: any APIKeyStoring
    /// The LaunchAgent that relaunches the app after a crash; nil where it cannot exist
    /// (tests, `swift run`).
    public var relaunchAgent: RelaunchAgent?
    /// A client's private directory for shared ssh connections; nil opens one per ssh.
    public var sshControlDirectory: @MainActor () -> SSHControlDirectory?
    /// Ends the port forwards a crashed run of the app left behind (a client's launch).
    public var sweepOrphanedForwards: @MainActor () -> Void
    /// A client's reconnect triggers (wake, network change, return to the app).
    public var reconnectTriggers: @MainActor () -> AsyncStream<ReconnectTrigger>?
    /// Where a client keeps the Studio's state for offline reading; nil keeps nothing.
    public var offlineCache: OfflineCache?
    /// Touch ID or the account password, for the app lock.
    public var authenticator: any DeviceAuthenticating
    /// Where sleep, wake and screen-lock notifications are observed.
    public var workspaceEvents: NotificationCenter
    /// Reports keys and clicks in the app, for the lock's idle countdown.
    public var observeActivity: @MainActor (@escaping @MainActor () -> Void) -> Void
    /// Installs the Undo toast's ⌘Z monitor for the model (`UndoKeyMonitor`); its token
    /// goes to `removeUndoKey` when the app quits. The default installs nothing.
    public var installUndoKey: @MainActor (AppModel) -> Any?
    public var removeUndoKey: @MainActor (Any) -> Void
    /// The app's SSH key setup; nil leaves it out (tests that do not exercise it).
    public var access: AccessEnvironment?
    /// Where downloaded artifacts go: `Downloads/Octopod` in the user's home for the app.
    public var downloadRoot: URL
    /// Where `client-perf.log` goes while the host's logs folder is not in use:
    /// `~/Library/Logs/Octopod` in the app (`DiagnosticsLog`); nil writes no log.
    public var userLogs: URL?
    /// Shows files in Finder (Settings' **Show in Finder**); nil shows nothing.
    public var revealer: (any ArtifactRevealing)?
    /// The laptop benchmark, when the app was launched with `--octopod-benchmark`; nil
    /// otherwise (always in tests that do not run one).
    public var benchmark: BenchmarkLaunch?

    public init(
        store: RoleStore,
        options: Result<LaunchOptions, LaunchOptionsError>,
        executable: URL?,
        launcher: any ProcessLauncher,
        notificationCenter: (any UserNotificationCentering)?,
        loginService: (any LoginItemService)?,
        isAppActive: @escaping @MainActor () -> Bool,
        activateApp: @escaping @MainActor () -> Void,
        makeRuntime: @escaping @MainActor (HostPaths, URL?, LoginItem?) -> HostRuntime,
        apiKeys: any APIKeyStoring,
        downloadRoot: URL,
        appEvents: NotificationCenter = .default,
        log: @escaping @MainActor (String) -> Void,
        makeUpdater: @escaping @MainActor (@escaping @MainActor () -> String?) -> (any Updater)? = { _ in nil },
        versionLabel: String = AppVersion.label(info: nil),
        sidebarPreferences: SidebarPreferences = SidebarPreferences(defaults: .standard),
        sessionDefaults: SessionDefaults = SessionDefaults(defaults: .standard),
        applyAppearance: @escaping @MainActor (AppearanceChoice) -> Void = { _ in },
        fontFamilies: @escaping @MainActor () -> [String] = TerminalFont.installedFamilies,
        home: String = NSHomeDirectory(),
        relaunchAgent: RelaunchAgent? = nil,
        sshControlDirectory: @escaping @MainActor () -> SSHControlDirectory? = { nil },
        sweepOrphanedForwards: @escaping @MainActor () -> Void = {},
        reconnectTriggers: @escaping @MainActor () -> AsyncStream<ReconnectTrigger>? = { nil },
        offlineCache: OfflineCache? = nil,
        authenticator: any DeviceAuthenticating = LocalDeviceAuthenticator(),
        workspaceEvents: NotificationCenter = NotificationCenter(),
        observeActivity: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = { _ in },
        installUndoKey: @escaping @MainActor (AppModel) -> Any? = { _ in nil },
        removeUndoKey: @escaping @MainActor (Any) -> Void = { _ in },
        access: AccessEnvironment? = nil,
        userLogs: URL? = nil,
        revealer: (any ArtifactRevealing)? = nil,
        benchmark: BenchmarkLaunch? = nil
    ) {
        self.benchmark = benchmark
        self.userLogs = userLogs
        self.revealer = revealer
        self.installUndoKey = installUndoKey
        self.downloadRoot = downloadRoot
        self.removeUndoKey = removeUndoKey
        self.relaunchAgent = relaunchAgent
        self.sshControlDirectory = sshControlDirectory
        self.sweepOrphanedForwards = sweepOrphanedForwards
        self.reconnectTriggers = reconnectTriggers
        self.offlineCache = offlineCache
        self.authenticator = authenticator
        self.workspaceEvents = workspaceEvents
        self.observeActivity = observeActivity
        self.access = access
        self.applyAppearance = applyAppearance
        self.fontFamilies = fontFamilies
        self.home = home
        self.apiKeys = apiKeys
        self.store = store
        self.options = options
        self.executable = executable
        self.launcher = launcher
        self.notificationCenter = notificationCenter
        self.loginService = loginService
        self.isAppActive = isAppActive
        self.activateApp = activateApp
        self.makeRuntime = makeRuntime
        self.appEvents = appEvents
        self.log = log
        self.makeUpdater = makeUpdater
        self.versionLabel = versionLabel
        self.sidebarPreferences = sidebarPreferences
        self.sessionDefaults = sessionDefaults
    }

    /// The log line for the launch sweep of forwards a crashed run left behind.
    public static func forwardsNotice(ended: Int) -> String {
        ended == 0
            ? "ports: no forwarded ports were left over from an earlier run"
            : "ports: ended \(ended) forwarded port(s) left over from an earlier run"
    }

    /// The shared-connection directory, or nil (each ssh then connects on its own) when no
    /// candidate is safe. Either way it is logged.
    public static func controlDirectory(candidates: [String], log: @MainActor (String) -> Void) -> SSHControlDirectory? {
        do {
            let directory = try SSHControlDirectory.prepare(candidates: candidates)
            log("ssh: sharing connections through \(directory.path)")
            return directory
        } catch {
            log("ssh: not sharing connections, no safe control directory (\(error))")
            return nil
        }
    }

    public static func notificationCenter(
        isBundled: Bool,
        make: @MainActor () -> any UserNotificationCentering
    ) -> (any UserNotificationCentering)? {
        isBundled ? make() : nil
    }
}

/// The role picker's draft. The control socket path follows `user@host` until the user
/// types their own.
@MainActor
@Observable
public final class SetupForm {
    public var role: AppRole
    public var host: String {
        didSet { followHost() }
    }
    public var socketPath: String
    @ObservationIgnored private var suggestedPath: String?

    public init(role: AppRole = .both, client: ClientConfig? = nil) {
        self.role = role
        host = client?.host.value ?? ""
        socketPath = client?.socketPath ?? ""
    }

    private func followHost() {
        guard socketPath.isEmpty || socketPath == suggestedPath,
              let suggestion = ClientConfig.defaultSocketPath(forHost: host)
        else { return }
        suggestedPath = suggestion
        socketPath = suggestion
    }

    public var clientConfig: ClientConfig? {
        ClientConfig(host: host, socketPath: socketPath)
    }

    public var canContinue: Bool {
        role != .client || clientConfig != nil
    }

    /// What to fix before continuing as a client, or nil (also while nothing is typed yet).
    public var problem: String? {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = socketPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard role == .client, !host.isEmpty else { return nil }
        if HostAddress(host) == nil {
            return "Enter host or user@host: letters, digits, “.”, “_” and “-”."
        }
        if path.isEmpty {
            return "Enter the control socket’s absolute path on the Studio."
        }
        return ClientConfig.isValidSocketPath(path)
            ? nil
            : "The socket path must be absolute and plain: no quotes, “$”, “~” or backslashes."
    }
}

/// The app's top level: the role picker on first launch, then one coordinator for the
/// chosen role, for the life of the app (independent of windows).
@MainActor
@Observable
public final class AppShell {
    public static let windowID = "main"

    public enum Phase: Equatable, Sendable {
        case choosingRole
        case running(AppRole)
        case failed(String)
    }

    public let model: AppModel
    public let setup: SetupForm
    /// The main window's sidebar: rail or pinned open, kept across windows and launches.
    public let sidebar: SidebarLayout
    public private(set) var phase: Phase
    @ObservationIgnored private let environment: AppEnvironment
    @ObservationIgnored private(set) var coordinator: AppCoordinator?
    @ObservationIgnored private(set) var notifications: NotificationRouter?
    @ObservationIgnored private var running: Task<Void, Never>?
    /// The previous role's stop, which the next role waits for (it frees the sockets).
    @ObservationIgnored private var pendingStop: Task<Void, Never>?
    @ObservationIgnored private var terminationObserver: (any NSObjectProtocol)?
    /// The Undo toast's ⌘Z (`UndoKeyMonitor`), removed when the app quits.
    @ObservationIgnored private(set) var undoKeyMonitor: Any?
    /// Set by a scene view that can open the main window.
    @ObservationIgnored public var windowOpener: (@MainActor () -> Void)?
    /// The self-updater, or nil when updates are off.
    @ObservationIgnored public private(set) var updater: (any Updater)?
    /// The Settings window's app-wide choices.
    @ObservationIgnored public private(set) var settings: AppSettings!
    /// Performance diagnostics (`client-perf.log`), on while the setting is.
    @ObservationIgnored public private(set) var diagnostics: PerfDiagnostics!
    /// Where the diagnostics log is written (`DiagnosticsLog`).
    @ObservationIgnored public private(set) var diagnosticsLog: DiagnosticsLog!
    /// The laptop benchmark's run, while it runs (`--octopod-benchmark`).
    @ObservationIgnored private(set) var benchmarkRun: Task<BenchmarkResult, Never>?
    /// The host's own settings, while this Mac runs the host.
    public private(set) var hostSettings: HostSettings?
    /// The supervisor's API key, while this Mac runs the host (which owns the key).
    public private(set) var supervisorKey: SupervisorKeySettings?
    /// Keeping the Studio awake and recovering it, while this Mac runs the host.
    public private(set) var resilience: StudioResilience?
    /// A client's shared ssh options (live terminals use them too); nil otherwise.
    public private(set) var sshOptions: SSHOptions?
    /// A client's shared ssh master, closed when quitting.
    @ObservationIgnored private(set) var sshMaster: SSHMaster?
    /// The laptop's app lock (it applies in the client role only).
    public let lock: AppLock
    /// The SSH key setup assistant; nil where the environment has none.
    public private(set) var access: AccessSetup?
    @ObservationIgnored private var lockWatch: Task<Void, Never>?
    @ObservationIgnored private var workspaceObservers: [any NSObjectProtocol] = []
    @ObservationIgnored private var activationObservers: [any NSObjectProtocol] = []
    /// What makes the app lock: the Mac sleeping or waking, its screen sleeping, and
    /// another user taking the screen (fast user switching, the login window).
    static let lockingEvents = [
        NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
        NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
    ]

    /// The app leaving and coming back to the front, for the lock's own prompt: back in
    /// front while locked, it asks for Touch ID (`AppLock.appBecameActive`).
    static func observeActivation(of lock: AppLock, on center: NotificationCenter) -> [any NSObjectProtocol] {
        [
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: nil) { _ in
                MainActor.assumeIsolated { lock.appResignedActive() }
            },
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil) { _ in
                MainActor.assumeIsolated { _ = Task { await lock.appBecameActive() } }
            },
        ]
    }

    public init(environment: AppEnvironment, model: AppModel = AppModel()) {
        self.environment = environment
        self.model = model
        model.useSessionDefaults(environment.sessionDefaults)
        model.useDownloadRoot(environment.downloadRoot)
        // Giving a standing grant asks for Touch ID or the Mac's password first.
        model.grants.authenticator = environment.authenticator
        let store = environment.store
        let client = store.clientConfig
        setup = SetupForm(role: store.role ?? .both, client: client)
        sidebar = SidebarLayout(preferences: environment.sidebarPreferences)
        phase = .choosingRole
        lock = AppLock(preferences: store.lockPreferences, authenticator: environment.authenticator, isAppActive: environment.isAppActive)
        updater = environment.makeUpdater { [weak self] in self?.updateNotice }
        settings = AppSettings(
            preferences: store.preferences,
            updater: updater,
            applyAppearance: environment.applyAppearance,
            fontFamilies: environment.fontFamilies
        )
        model.toolSteps = settings.toolSteps
        settings.onToolStepsChange = { [model] in model.toolSteps = $0 }
        startDiagnostics()
        model.attention.use(store: store.preferences.attentionMarks)
        let preferences = store.preferences
        model.supervisorPage.useGoalsColumnPreference(collapsed: preferences.supervisorGoalsHidden) {
            preferences.supervisorGoalsHidden = $0
        }
        model.sessionInspector.useShownPreference(preferences.sessionInspectorShown) {
            preferences.sessionInspectorShown = $0
        }
        model.attention.stuckAfter = { [settings] in settings!.attention.stuckInterval }
        undoKeyMonitor = environment.installUndoKey(model)
        // Posted on the main thread just before the app exits; the block runs synchronously.
        terminationObserver = environment.appEvents.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.prepareForTermination() }
        }
        let lock = lock
        workspaceObservers = Self.lockingEvents.map { name in
            environment.workspaceEvents.addObserver(forName: name, object: nil, queue: nil) { _ in
                MainActor.assumeIsolated { lock.lock() }
            }
        }
        environment.observeActivity { lock.noteActivity() }
        activationObservers = Self.observeActivation(of: lock, on: environment.appEvents)
        startBenchmark()
        let options: LaunchOptions
        switch environment.options {
        case .success(let parsed):
            options = parsed
        case .failure(let error):
            phase = .failed("\(error.message).")
            return
        }
        if !options.ignoredVariables.isEmpty {
            let names = options.ignoredVariables.joined(separator: ", ")
            environment.log("launch: ignored \(names) (honoured only with --host-only)")
        }
        if let role = store.role {
            start(role, client: client)
        }
    }

    public var versionLabel: String { environment.versionLabel }

    /// Performance diagnostics, on as the setting says, writing to the host's logs folder
    /// while this Mac runs the host and to the user's logs folder otherwise (`DiagnosticsLog`).
    private func startDiagnostics() {
        let store = environment.store
        let log = DiagnosticsLog(
            hostLogs: try? environment.options.get().paths.logsDir, userLogs: environment.userLogs,
            role: { [weak self] in self?.role ?? store.role }, home: environment.home, revealer: environment.revealer)
        diagnosticsLog = log
        let diagnostics = PerfDiagnostics(
            model: model, makeWriter: { log.writer() },
            link: { [weak self] in PerfDiagnostics.linkName(isRemote: self?.terminalHost != nil) })
        self.diagnostics = diagnostics
        settings.onDiagnosticsChange = { diagnostics.set(on: $0) }
        diagnostics.set(on: settings.performanceDiagnostics)
    }

    /// The benchmark the launch asked for: it waits for the role to run and connect.
    private func startBenchmark() {
        guard let launch = environment.benchmark else { return }
        let output = BenchmarkOutput(
            directory: launch.directory, tag: try? launch.options.get().tag, date: Date(), log: environment.log)
        let run = BenchmarkRun(
            options: launch.options, app: ShellBenchmarkApp(launch: launch, shell: self), output: output, timing: launch.timing,
            deliver: launch.deliver)
        benchmarkRun = Task { await run.run() }
    }

    /// The update prompt's line about pending decisions: only where the host runs, since
    /// only there does the update restart the engine that holds them.
    var updateNotice: String? {
        Self.updateNotice(phase: phase, pending: model.waitingCount)
    }

    static func updateNotice(phase: Phase, pending: Int) -> String? {
        guard case .running(let role) = phase, role.runsHost else { return nil }
        return UpdateNotice.pendingDecisions(pending)
    }

    /// Which Studio a role talks to: a laptop's SSH target, or the Studio's own host.
    static func hostIdentity(role: AppRole, client: ClientConfig?) -> String {
        role == .client ? "ssh:" + (client?.host.value ?? "") : "this-mac"
    }

    public var terminalHost: HostAddress? {
        guard case .running(.client) = phase else { return nil }
        return environment.store.clientConfig?.host
    }

    /// Saves the picked role and starts it. Does nothing until the form is valid.
    public func choose() {
        guard phase == .choosingRole, setup.canContinue else { return }
        let client = setup.role == .client ? setup.clientConfig : nil
        environment.store.save(role: setup.role, clientConfig: client)
        start(setup.role, client: client)
    }

    /// Stops the current role and shows the picker again. Refused while the app is locked:
    /// leaving the role would also leave the lock.
    public func changeRole() {
        guard case .running = phase, !lock.isLocked else { return }
        environment.store.reset()
        // The cache belongs to the old role's Studio.
        environment.offlineCache?.clear()
        let stopping = coordinator
        coordinator = nil
        notifications = nil
        hostSettings = nil
        supervisorKey = nil
        resilience = nil
        sshOptions = nil
        sshMaster = nil
        access = nil
        model.approvalGate = nil
        model.appLock = nil
        model.presenceSigner = nil
        lock.deactivate()
        lockWatch?.cancel()
        lockWatch = nil
        running = nil
        model.ports.use(nil)
        phase = .choosingRole
        pendingStop = Task { await stopping?.stop() }
    }

    /// The current role, or nil while choosing one (or after a failed launch).
    public var role: AppRole? {
        guard case .running(let role) = phase else { return nil }
        return role
    }

    /// Quitting, while the app waits (`applicationShouldTerminate` answers `.terminateLater`):
    /// what an Undo toast holds back is committed, then up to `limit` passes until it is
    /// written and the host has answered it (`AppCoordinator.settle`). Only then does the
    /// app go on to `willTerminate`, which closes the connection.
    public func prepareToQuit(within limit: Duration = AppShell.quitFlushLimit) async {
        model.flushHeldAction()
        _ = await coordinator?.settle(within: limit)
        // Then the host's agents (`HostEngine.shutdownSessions`, with its own limit).
        await coordinator?.stopHostSessions()
    }

    public static let quitFlushLimit: Duration = .seconds(2)

    /// Quitting: the host's sockets are removed before the app exits (synchronously, as
    /// nothing asynchronous runs after `willTerminate`), then the rest is shut down.
    func prepareForTermination() {
        if let token = undoKeyMonitor {
            environment.removeUndoKey(token)
        }
        undoKeyMonitor = nil
        coordinator?.stopHost()
        // Forwards first, each on a connection of its own; then the masters.
        model.ports.stopAll()
        sshMaster?.exitBlocking()
        // The app's key has a master of its own (`SSHOptions.controlPath`).
        if case .app(let identity) = terminalAccess, let master = sshMaster {
            master.with(identity: identity).exitBlocking()
        }
        Task { await shutdown() }
    }

    /// Brings the main window forward (menu bar, notifications).
    public func openWindow() {
        environment.activateApp()
        windowOpener?()
    }

    /// Stops the role and waits for it to finish.
    public func shutdown() async {
        await coordinator?.stop()
        await running?.value
    }

    private func start(_ role: AppRole, client: ClientConfig?) {
        guard case .success(let options) = environment.options,
              let endpoint = ConnectionFactory.endpoint(
                role: role, client: client, localSocket: options.paths.controlSocket.path)
        else { return }
        let host = role.runsHost ? makeRuntime(options.paths) : nil
        if role == .client {
            loginItem?.disable()
        }
        let router = NotificationRouter(
            center: environment.notificationCenter,
            model: model,
            isAppActive: environment.isAppActive,
            onOpen: { [weak self] in self?.openWindow() },
            isEnabled: { [settings] in settings!.showsNotifications },
            kindEnabled: { [settings] kind in settings!.attention.notifies(kind) }
        )
        if let settings {
            router.suggestionNotices = settings.suggestions
        }
        model.followSuggestions()
        let launcher = environment.launcher
        let remote = RemoteParts(endpoint: endpoint, environment: environment)
        sshOptions = remote?.options
        sshMaster = remote?.master
        let shared = remote?.options ?? .standalone
        let identity = identityProvider
        if role == .client {
            // Before any forward of this run exists: what is found is left over.
            environment.sweepOrphanedForwards()
        }
        model.ports.use(PortsModel.forwarder(role: role, client: client, identity: identity))
        let coordinator = AppCoordinator(
            role: role,
            model: model,
            makeConnection: { _ in
                ConnectionFactory.connection(
                    to: endpoint, launcher: launcher, sshOptions: shared, identity: { try identity?.identity() })
            },
            host: host,
            notifications: router,
            triggers: remote?.triggers,
            cache: remote?.cache
        )
        self.coordinator = coordinator
        notifications = router
        hostSettings = role.runsHost ? makeHostSettings(options.paths.config, coordinator: coordinator) : nil
        supervisorKey = role.runsHost ? makeSupervisorKey(coordinator: coordinator) : nil
        resilience = host.map { makeResilience(options.paths, runtime: $0) }
        access = environment.access.map { access in
            AccessSetup(
                environment: access, preferences: environment.store.accessPreferences, loadDevices: coordinator.hostClients,
                authenticator: environment.authenticator)
        }
        if role == .client {
            // The laptop: locked from launch, and approvals go through the lock.
            lock.activate()
            model.approvalGate = lock
            model.appLock = lock
            // Sensitive requests are signed with the approval key, when there is one.
            model.presenceSigner = environment.access.map { EnclavePresenceSigner(store: $0.presenceKeys) }
            lockWatch = Task { [lock] in await lock.runIdleWatch() }
        }
        // A revoke kept while the link was down goes only to the Studio it was asked of.
        model.useHostIdentity(Self.hostIdentity(role: role, client: environment.store.clientConfig))
        phase = .running(role)
        // Every launch, and every connection the user sets up, lands on Home.
        model.show(.home)
        let previous = pendingStop
        running = Task {
            await previous?.value
            await coordinator.start()
        }
    }

    private func makeHostSettings(_ config: URL, coordinator: AppCoordinator) -> HostSettings {
        HostSettings(
            url: config, home: environment.home,
            reload: coordinator.reloadHostConfig, testPhone: coordinator.testPhoneApprovals)
    }

    private func makeResilience(_ paths: HostPaths, runtime: HostRuntime) -> StudioResilience {
        StudioResilience(
            url: paths.resilienceConfig, runtime: runtime, agent: environment.relaunchAgent,
            executable: environment.executable, loginItem: loginItem, loginService: environment.loginService)
    }

    /// The app's SSH identity for connections from this Mac, where the setup is available.
    private var identityProvider: AppIdentityProvider? {
        environment.access.map { AppIdentityProvider(preferences: environment.store.accessPreferences, paths: $0.keyPaths) }
    }

    /// How the live terminal's ssh authenticates right now.
    public var terminalAccess: TerminalAccess {
        identityProvider?.terminalAccess ?? .personal
    }

    /// The Studio this laptop is set up for, in the client role.
    public var clientConfig: ClientConfig? {
        role == .client ? environment.store.clientConfig : nil
    }

    /// The host's folder on this Mac, where it runs one.
    public var hostPaths: HostPaths? {
        guard role?.runsHost == true, case .success(let options) = environment.options else { return nil }
        return options.paths
    }

    /// Storing or removing the key changes what the supervisor may do: the host looks
    /// again and tells its clients.
    private func makeSupervisorKey(coordinator: AppCoordinator) -> SupervisorKeySettings {
        SupervisorKeySettings(store: environment.apiKeys) {
            Task { _ = await coordinator.reloadHostConfig() }
        }
    }

    private var loginItem: LoginItem? {
        guard let service = environment.loginService else { return nil }
        return LoginItem(service: service, log: environment.log)
    }

    private func makeRuntime(_ paths: HostPaths) -> HostRuntime {
        environment.makeRuntime(paths, HostRuntime.helperFolder(executable: environment.executable), loginItem)
    }
}

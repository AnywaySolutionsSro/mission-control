import AppKit
import Darwin
import Foundation
import MCAccess
import MCClient
import MCHost
import MCUI
import MCUpdate
import Network
import ServiceManagement
import SwiftUI
import UserNotifications

@main
enum Main {
    @MainActor static func main() {
        // Before anything opens it: the data folder from before the rename moves to
        // `Octopod`, leaving a link at the old path for sessions still running.
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let options = Result { () throws(LaunchOptionsError) in
            try LaunchOptions.current().withStandardFolder(support: support, log: AppLog.notice)
        }
        Startup.options = options
        if HeadlessHost.launch(
            options: options, executable: Bundle.main.executableURL, makeRuntime: HostRuntime.headless,
            until: TerminationSignals.waitForTermination, report: HeadlessHost.standardError, exit: { exit($0) }
        ) { dispatchMain() }
        OctopodApp.main()
    }
}

/// What `Main` decided before the app's scenes exist.
@MainActor
enum Startup {
    static var options: Result<LaunchOptions, LaunchOptionsError> = Result { () throws(LaunchOptionsError) in
        try LaunchOptions.current()
    }
}

/// Holds quitting until what an Undo toast holds back has reached the host (or 2 s passed).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var shell: AppShell?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let shell = Self.shell else { return .terminateNow }
        Task {
            await shell.prepareToQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

struct OctopodApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var shell: AppShell

    init() {
        let shell = AppShell(
            environment: .live(
                notifications: UNUserNotificationCenter.current, options: Startup.options, makeRuntime: HostRuntime.standard))
        _shell = State(initialValue: shell)
        AppDelegate.shell = shell
    }

    var body: some Scene {
        Window("Octopod", id: AppShell.windowID) { ShellView(shell: shell) }
            .commands { AppCommands(shell: shell) }
        MenuBarExtra {
            MenuBarView(model: shell.model, lock: shell.lock, onOpen: shell.openWindow)
        } label: {
            MenuBarLabel(shell: shell)
        }
        .menuBarExtraStyle(.window)
        Settings { SettingsView(shell: shell) }
    }
}

/// The one place where a host is given the real system: the app's own tmux server, the
/// user's home, real processes, the network, the Keychain, the login shell and real agents.
/// Nothing else in `Sources/` names these, and no test may reach this file's factories
/// (`LiveDefaultsTests` checks both).
extension HostRuntime {
    /// The windowed app's host: its supervisor reads its API key from the Keychain (where
    /// Settings stores it) and runs its initiative checks.
    @MainActor static func standard(paths: HostPaths, helpers: URL?, loginItem: LoginItem?) -> HostRuntime {
        live(
            paths: paths, helpers: helpers, tmuxServer: TerminalCommand.tmuxServer, loginItem: loginItem,
            keys: KeychainAPIKeyStore(backend: SystemKeychain()), runsInitiative: true)
    }

    /// The headless host (`--host-only`): the launch names its folder and, in e2e runs, its
    /// own tmux server. It reads no API key.
    @MainActor static func headless(_ launch: LaunchOptions, executable: URL?) -> HostRuntime {
        live(
            paths: launch.paths, helpers: HostRuntime.helperFolder(executable: executable),
            tmuxServer: launch.tmuxServer ?? TerminalCommand.tmuxServer, loginItem: nil, keys: NoAPIKey(),
            runsInitiative: launch.runsInitiative)
    }

    @MainActor private static func live(
        paths: HostPaths, helpers: URL?, tmuxServer: String, loginItem: LoginItem?, keys: any APIKeyProvider,
        runsInitiative: Bool
    ) -> HostRuntime {
        let log = AppLog.host(writingTo: paths.logsDir)
        let agentEnvironment = AgentEnvironment.scrubbed(ProcessInfo.processInfo.environment, path: nil)
        return HostRuntime(
            paths: paths, helpers: helpers, tmuxServer: tmuxServer, home: NSHomeDirectory(),
            // The agents' probes and updates (and tmux) get the environment the agents get, so a
            // probe never reports a sign-in by an API key that sessions do not have (Z3 M-5).
            runner: SystemProcessRunner(environment: agentEnvironment),
            updateRunner: SystemProcessRunner(timeout: .seconds(600), environment: agentEnvironment),
            // This Mac's git, located once: every part of the host runs it.
            git: GitTools.locate(lookup: SystemProcessRunner(timeout: .seconds(15), outputLimit: 1 << 16), isExecutable: GitTools.isExecutableFile),
            hookProcesses: SpawnedHookProcess(),
            portRunner: SystemProcessRunner(timeout: PortScanner.timeout, outputLimit: PortScanner.outputLimit),
            http: URLSessionPoster(), replies: URLSessionNtfyStream(), secrets: KeychainSecretStore(),
            loginItem: loginItem, loginPath: LoginShellPath.live(), keys: keys, powerAssertions: IOKitPowerAssertions(),
            bootTime: { RunMarker.kernelBootTime() }, agentRuntime: AgentRuntime.live(log: log).brokered(by: BrokerRuntime.live(
                dataRoot: paths.root, build: HostRuntime.appBuild,
                keepAwake: ResilienceConfig.load(from: paths.resilienceConfig).keepAwake,
                isRunning: BrokerScanner.isRunning, signal: { Darwin.kill($0, $1) })),
            orphanProbe: OrphanReaper.Probe.live, runsInitiative: runsInitiative, log: log)
    }
}

/// The shell's side of the same rule: the one place where the app is given this process's
/// own defaults, bundle, SSH, notifications, login item, updater, Keychain and key monitors.
/// No test may call it (`LiveDefaultsTests`); tests build an `AppEnvironment` of fakes.
extension AppEnvironment {
    /// This process: standard defaults, its arguments, `/usr/bin/ssh`, and notifications
    /// only inside an app bundle (the notification center aborts an unbundled executable,
    /// so `notifications` is called only then).
    static func live(
        notifications: @escaping @MainActor () -> any UserNotificationCentering,
        options: Result<LaunchOptions, LaunchOptionsError> = Result { () throws(LaunchOptionsError) in
            try LaunchOptions.current()
        },
        makeRuntime: @escaping @MainActor (HostPaths, URL?, LoginItem?) -> HostRuntime
    ) -> AppEnvironment {
        AppEnvironment(
            store: RoleStore(defaults: .standard),
            options: options,
            executable: Bundle.main.executableURL,
            launcher: SSHChannel.defaultLauncher,
            notificationCenter: notificationCenter(
                isBundled: Bundle.main.bundleURL.pathExtension == "app",
                make: notifications
            ),
            loginService: SMAppService.mainApp,
            isAppActive: { NSApplication.shared.isActive },
            activateApp: { NSApplication.shared.activate() },
            makeRuntime: makeRuntime,
            apiKeys: KeychainAPIKeyStore(backend: SystemKeychain()),
            downloadRoot: ArtifactDownloader.defaultRoot(home: FileManager.default.homeDirectoryForCurrentUser),
            log: AppLog.notice,
            makeUpdater: { notice in SparkleUpdater.live(notice: notice, log: AppLog.notice) },
            versionLabel: AppVersion.label(info: Bundle.main.infoDictionary),
            applyAppearance: { NSApplication.shared.appearance = $0.appearance },
            relaunchAgent: RelaunchAgent.standard(bundleIdentifier: Bundle.main.bundleIdentifier),
            sshControlDirectory: { controlDirectory(candidates: SSHControlDirectory.standardCandidates(), log: AppLog.notice) },
            sweepOrphanedForwards: {
                let ended = OrphanedForwards.sweep(listing: LiveSystem.processListing()) { _ = kill($0, SIGTERM) }
                AppLog.notice(forwardsNotice(ended: ended))
            },
            reconnectTriggers: { ReconnectTriggers.events(from: LiveSystem.reconnectSources()) },
            offlineCache: .standard(),
            workspaceEvents: NSWorkspace.shared.notificationCenter,
            observeActivity: { note in
                ActivityMonitor.install(note) { NSEvent.addLocalMonitorForEvents(matching: $0, handler: $1) }
            },
            installUndoKey: { model in
                UndoKeyMonitor.install(for: model) { NSEvent.addLocalMonitorForEvents(matching: $0, handler: $1) }
            },
            removeUndoKey: { NSEvent.removeMonitor($0) },
            access: LiveSystem.access(),
            userLogs: DiagnosticsLog.userLogsFolder(
                library: FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]),
            revealer: NSWorkspace.shared,
            benchmark: BenchmarkOptions.parse(ProcessInfo.processInfo.arguments).map { options in
                BenchmarkLaunch(
                    options: options, directory: BenchmarkOutput.folder(home: FileManager.default.homeDirectoryForCurrentUser),
                    windows: { NSApplication.shared.windows }, screens: { NSScreen.screens },
                    pointer: { NSEvent.mouseLocation }, quit: { NSApplication.shared.terminate(nil) })
            }
        )
    }
}

/// The pieces of the live environment that read or signal the real system. They are here,
/// and nowhere else, so that no test can run them (`LiveDefaultsTests`).
enum LiveSystem {
    /// This user's processes as `ps` lists them, or nil when `ps` cannot be run.
    static func processListing() -> String? {
        let process = Process()
        let output = Pipe()
        process.executableURL = OrphanedForwards.ps
        process.arguments = OrphanedForwards.psArguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// The Mac's wake notifications, `NWPathMonitor`, and the app's activation.
    static func reconnectSources() -> ReconnectTriggerSources {
        .observing(workspaceCenter: NSWorkspace.shared.notificationCenter, appCenter: .default, paths: pathUpdates)
    }

    /// Every path `NWPathMonitor` reports, the current one first.
    static func pathUpdates() -> AsyncStream<NetworkPath> {
        let (stream, continuation) = AsyncStream<NetworkPath>.makeStream()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            continuation.yield(NetworkPath(
                isSatisfied: path.status == .satisfied, interfaces: path.availableInterfaces.map(\.name),
                gateways: path.gateways.map(String.init(describing:))))
        }
        continuation.onTermination = { _ in monitor.cancel() }
        monitor.start(queue: DispatchQueue(label: "octopod.path-monitor"))
        return stream
    }

    /// The app's own key folder, the real tools, the user's `~/.ssh` and the general pasteboard.
    static func access() -> AccessEnvironment {
        AccessEnvironment(
            keyPaths: .standard(), runner: SystemProcessRunner(),
            authorizedKeys: .standard(home: FileManager.default.homeDirectoryForCurrentUser), pasteboard: .general
        )
    }
}

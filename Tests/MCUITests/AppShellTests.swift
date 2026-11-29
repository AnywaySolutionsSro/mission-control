import AppKit
import Foundation
import MCClient
import MCHost
import MCProtocol
import MCUpdate
import ServiceManagement
import Testing
@testable import MCUI

@MainActor
final class ShellRig {
    let scratch = ScratchDefaults()
    let root: HostRoot
    let center = FakeNotificationCenter()
    let login = FakeLoginService(status: .notRegistered)
    let launcher = RecordingLauncher()
    let appEvents = NotificationCenter()
    /// Never the real Keychain.
    let keys = FakeAPIKeyStore()
    var activations = 0
    var runtimes: [(HostPaths, URL?, Bool)] = []

    init() throws {
        root = try HostRoot()
    }

    deinit {
        root.cleanUp()
    }

    var store: RoleStore { RoleStore(defaults: scratch.defaults) }

    func environment(
        options: Result<LaunchOptions, LaunchOptionsError>? = nil,
        loginService: Bool = true,
        makeUpdater: (@MainActor (@escaping @MainActor () -> String?) -> (any Updater)?)? = nil,
        version: String? = nil,
        log: @escaping @MainActor (String) -> Void = { _ in }
    ) -> AppEnvironment {
        var environment = baseEnvironment(options: options, loginService: loginService, log: log)
        if let makeUpdater { environment.makeUpdater = makeUpdater }
        if let version { environment.versionLabel = version }
        return environment
    }

    private func baseEnvironment(
        options: Result<LaunchOptions, LaunchOptionsError>?,
        loginService: Bool,
        log: @escaping @MainActor (String) -> Void
    ) -> AppEnvironment {
        AppEnvironment(
            store: store,
            options: options ?? .success(LaunchOptions(hostOnly: false, hostRoot: root.paths.root)),
            executable: URL(fileURLWithPath: "/usr/bin/MissionControl"),
            launcher: launcher,
            notificationCenter: center,
            loginService: loginService ? login : nil,
            isAppActive: { false },
            // Held weakly: the app may outlive the rig, and a late call must not trap.
            activateApp: { [weak self] in self?.activations += 1 },
            makeRuntime: { [weak self] paths, hook, loginItem in
                self?.runtimes.append((paths, hook, loginItem != nil))
                return HostRuntime(
                    paths: paths, hookBinary: URL(fileURLWithPath: "/usr/bin/true"),
                    runner: NoTmuxRunner(), http: NoHTTP(), loginItem: loginItem, loginPath: stubLoginPath(), powerAssertions: NoPowerAssertions()
                )
            },
            apiKeys: keys,
            appEvents: appEvents,
            log: log,
            sidebarPreferences: SidebarPreferences(defaults: scratch.defaults),
            sessionDefaults: SessionDefaults(defaults: scratch.defaults)
        )
    }
}

@MainActor
@Suite(.serialized)
struct AppShellTests {
    @Test func firstLaunchShowsTheRolePicker() throws {
        let rig = try ShellRig()
        let shell = AppShell(environment: rig.environment())
        #expect(shell.phase == .choosingRole)
        #expect(shell.coordinator == nil)
        #expect(shell.setup.role == .both)
        #expect(shell.terminalHost == nil)
    }

    @Test func choosingTheStudioRoleStartsTheHostAndConnectsLocally() async throws {
        let rig = try ShellRig()
        let shell = AppShell(environment: rig.environment())
        shell.setup.role = .both
        shell.choose()
        #expect(shell.phase == .running(.both))
        #expect(rig.store.role == .both)
        #expect(rig.store.clientConfig == nil)
        #expect(await eventually { shell.model.connection == .connected })
        #expect(rig.runtimes.count == 1)
        #expect(rig.runtimes[0].0 == rig.root.paths)
        #expect(rig.runtimes[0].1 == nil) // /usr/bin has no mc-hook
        #expect(rig.runtimes[0].2)
        #expect(rig.login.registrations == 1)
        #expect(shell.terminalHost == nil)
        await shell.shutdown()
    }

    @Test func noLoginServiceMeansNoLoginItem() async throws {
        let rig = try ShellRig()
        rig.store.save(role: .both, clientConfig: nil)
        let shell = AppShell(environment: rig.environment(loginService: false))
        #expect(await eventually { shell.model.connection == .connected })
        #expect(rig.runtimes.first?.2 == false)
        await shell.shutdown()
    }

    @Test func aStoredClientRoleConnectsOverSSHAtLaunch() async throws {
        let rig = try ShellRig()
        let config = try #require(ClientConfig(host: "me@studio.local", socketPath: "/Users/me/control.sock"))
        rig.store.save(role: .client, clientConfig: config)
        let shell = AppShell(environment: rig.environment())
        #expect(shell.phase == .running(.client))
        #expect(shell.terminalHost == HostAddress("me@studio.local"))
        #expect(shell.setup.host == "me@studio.local")
        #expect(shell.setup.socketPath == "/Users/me/control.sock")
        #expect(await eventually { !rig.launcher.launches.withLock { $0.isEmpty } })
        #expect(rig.runtimes.isEmpty)
        await shell.shutdown()
    }

    @Test func aClientRoleWithoutAStudioAsksAgain() throws {
        let rig = try ShellRig()
        rig.store.save(role: .client, clientConfig: nil)
        let shell = AppShell(environment: rig.environment())
        #expect(shell.phase == .choosingRole)
        #expect(shell.setup.role == .client)
    }

    @Test func anInvalidHostRootIsShown() throws {
        let rig = try ShellRig()
        let shell = AppShell(environment: rig.environment(options: .failure(.invalidHostRoot)))
        #expect(shell.phase == .failed("MC_HOST_ROOT must be an absolute path."))
        shell.choose()
        #expect(shell.phase == .failed("MC_HOST_ROOT must be an absolute path."))
    }

    @Test func anInvalidTmuxServerIsShown() throws {
        let rig = try ShellRig()
        let shell = AppShell(environment: rig.environment(options: .failure(.invalidTmuxServer)))
        #expect(shell.phase == .failed("\(LaunchOptionsError.invalidTmuxServer.message)."))
    }

    @Test func choosingAClientNeedsAValidStudio() throws {
        let rig = try ShellRig()
        let shell = AppShell(environment: rig.environment())
        shell.setup.role = .client
        shell.choose()
        #expect(shell.phase == .choosingRole)
        shell.setup.host = "me@studio.local"
        shell.choose()
        #expect(shell.phase == .running(.client))
        #expect(rig.store.clientConfig?.socketPath == "/Users/me/Library/Application Support/Octopod/control.sock")
    }

    @Test func changingTheRoleStopsAndAsksAgain() async throws {
        let rig = try ShellRig()
        rig.store.save(role: .both, clientConfig: nil)
        let shell = AppShell(environment: rig.environment())
        #expect(await eventually { shell.model.connection == .connected })
        shell.changeRole()
        #expect(shell.phase == .choosingRole)
        #expect(rig.store.role == nil)
        #expect(shell.coordinator == nil)
        #expect(await eventually { !FileManager.default.fileExists(atPath: rig.root.paths.controlSocket.path) })
        shell.changeRole()
        #expect(shell.phase == .choosingRole)
    }

    @Test func openingTheWindowActivatesTheAppAndAsksTheOpener() throws {
        let rig = try ShellRig()
        let shell = AppShell(environment: rig.environment())
        shell.openWindow()
        var opened = 0
        shell.windowOpener = { opened += 1 }
        shell.openWindow()
        #expect(rig.activations == 2)
        #expect(opened == 1)
    }

    @Test func notificationsOpenTheWindow() async throws {
        let rig = try ShellRig()
        rig.store.save(role: .both, clientConfig: nil)
        let shell = AppShell(environment: rig.environment())
        let router = try #require(shell.notifications)
        router.respond(action: "OPEN", identifier: UUID().uuidString)
        #expect(rig.activations == 1)
        await shell.shutdown()
    }

    @Test func shutdownWithoutACoordinatorIsSafe() async throws {
        let rig = try ShellRig()
        await AppShell(environment: rig.environment()).shutdown()
    }

    @Test func theLiveEnvironmentIsSafeToBuildInTests() {
        var asked = false
        let live = AppEnvironment.live(notifications: {
            asked = true
            return FakeNotificationCenter()
        })
        // The test runner is not an app bundle, so the center is never even created.
        #expect(live.notificationCenter == nil)
        #expect(!asked)
        _ = live.isAppActive()
        live.activateApp()
        live.log("live environment test")
        live.applyAppearance(.system) // nil: follows macOS, as the app does by default
        #expect(NSApplication.shared.appearance == nil)
        #expect(live.fontFamilies().contains("Menlo"))
        #expect(live.appEvents === NotificationCenter.default)
        #expect(live.executable != nil)
        // The test runner's Info.plist has no update keys, so updates stay off.
        #expect(live.makeUpdater({ nil }) == nil)
        #expect(live.versionLabel == "Octopod (development build)")
        // A client shares ssh connections through a private directory in its caches,
        // checks the link on wake and network changes, and keeps an offline cache.
        #expect(live.sshControlDirectory()?.path.hasSuffix("/Library/Caches/mc-ssh") == true)
        #expect(live.reconnectTriggers() != nil)
        #expect(live.offlineCache?.directory.path.hasSuffix("/Library/Caches/Octopod") == true)
        let root = try? HostRoot()
        let runtime = live.makeRuntime(root!.paths, nil, nil)
        #expect(runtime.paths == root!.paths)
        root!.cleanUp()
    }

    @Test func notificationsNeedAnAppBundle() {
        let fake = FakeNotificationCenter()
        #expect(AppEnvironment.notificationCenter(isBundled: false, make: { fake }) == nil)
        #expect(AppEnvironment.notificationCenter(isBundled: true, make: { fake }) === fake)
    }

    @Test func theStandardRuntimeUsesTheRealDependencies() throws {
        let rig = try ShellRig()
        let runtime = HostRuntime.standard(paths: rig.root.paths, hookBinary: nil, loginItem: nil)
        #expect(runtime.paths == rig.root.paths)
    }
}

@MainActor
struct SetupFormTests {
    @Test func theSocketPathFollowsTheHostUntilEdited() {
        let form = SetupForm()
        form.host = "you@studio"
        #expect(form.socketPath == "/Users/you/Library/Application Support/Octopod/control.sock")
        form.host = "anna@studio.local"
        #expect(form.socketPath == "/Users/anna/Library/Application Support/Octopod/control.sock")
        form.socketPath = "/custom/control.sock"
        form.host = "you@studio"
        #expect(form.socketPath == "/custom/control.sock")
    }

    @Test func aHostWithoutAUserLeavesThePathAlone() {
        let form = SetupForm()
        form.host = "studio.local"
        #expect(form.socketPath.isEmpty)
    }

    @Test func problemsExplainWhatIsWrong() {
        let form = SetupForm()
        #expect(form.problem == nil)
        #expect(form.canContinue)
        form.role = .client
        #expect(form.problem == nil) // nothing typed yet
        #expect(!form.canContinue)
        form.host = "bad host"
        #expect(form.problem == "Enter host or user@host: letters, digits, “.”, “_” and “-”.")
        form.host = "studio.local"
        #expect(form.problem == "Enter the control socket’s absolute path on the Studio.")
        form.socketPath = "/tmp/$(x)"
        #expect(form.problem == "The socket path must be absolute and plain: no quotes, “$”, “~” or backslashes.")
        form.socketPath = "/tmp/control.sock"
        #expect(form.problem == nil)
        #expect(form.canContinue)
        #expect(form.clientConfig?.host.value == "studio.local")
    }

    @Test func prefillsFromAStoredConfig() throws {
        let config = try #require(ClientConfig(host: "me@studio", socketPath: "/x/control.sock"))
        let form = SetupForm(role: .client, client: config)
        #expect(form.role == .client)
        #expect(form.host == "me@studio")
        #expect(form.socketPath == "/x/control.sock")
    }
}

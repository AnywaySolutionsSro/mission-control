import AppKit
import Darwin
import Foundation
import MCHost
import MCProtocol
import ServiceManagement
import Synchronization
import Testing
@testable import MCUI

/// Power assertions that are only counted, so no test keeps this Mac awake.
final class NoPowerAssertions: PowerAssertions {
    private let count = Mutex(0)
    var created: Int { count.withLock { $0 } }
    func create(reason: String) -> UInt32? { count.withLock { $0 += 1; return UInt32($0) } }
    func release(_ id: UInt32) {}
}

/// Readiness answers by executable; tmux has no server; nothing real ever runs. `hold`
/// keeps `pmset` waiting until `release()`.
final class ReadinessRunner: ProcessRunning, Sendable {
    private let gate = Mutex<(held: Bool, waiting: CheckedContinuation<Void, Never>?)>((false, nil))

    init(hold: Bool = false) {
        gate.withLock { $0.held = hold }
    }

    func release() {
        let waiting = gate.withLock { state -> CheckedContinuation<Void, Never>? in
            state.held = false
            defer { state.waiting = nil }
            return state.waiting
        }
        waiting?.resume()
    }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        switch executable.path {
        case "/usr/bin/pmset":
            await withCheckedContinuation { continuation in
                let resumeNow = gate.withLock { state -> Bool in
                    guard state.held else { return true }
                    state.waiting = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
            return ProcessResult(status: 0, stdout: Data(" sleep 1\n womp 0\n autorestart 1\n".utf8), stderr: Data())
        case "/usr/bin/fdesetup":
            return ProcessResult(status: 0, stdout: Data("FileVault is On.\n".utf8), stderr: Data())
        default:
            return ProcessResult(status: 1, stdout: Data(), stderr: Data("no server running on /tmp/x".utf8))
        }
    }
}

@MainActor
@Suite(.serialized) struct StudioResilienceTests {
    static let executable = URL(fileURLWithPath: "/Applications/Octopod.app/Contents/MacOS/Octopod")

    @MainActor struct Rig {
        let root: HostRoot
        let agents: URL
        let login: FakeLoginService
        let runner = ReadinessRunner()

        init() throws {
            login = FakeLoginService(status: .enabled)
            root = try HostRoot()
            agents = root.base.appendingPathComponent("LaunchAgents")
        }

        var agent: RelaunchAgent { RelaunchAgent(directory: agents, bundleIdentifier: "com.x.mc")! }

        @MainActor func model(agent: Bool = true, executable: URL? = StudioResilienceTests.executable, runtime: Bool = true) -> StudioResilience {
            StudioResilience(
                url: root.paths.resilienceConfig,
                runtime: runtime ? HostRuntime.fake(paths: root.paths, hookBinary: nil, runner: runner, loginPath: nil, powerAssertions: NoPowerAssertions()) : nil,
                agent: agent ? self.agent : nil, executable: executable,
                loginItem: LoginItem(service: login, log: { _ in }), loginService: login)
        }
    }

    @Test func loadsAndSavesEachSwitch() async throws {
        let rig = try Rig()
        defer { rig.root.cleanUp() }
        let model = rig.model()
        #expect(model.keepAwake && !model.autoResume && !model.relaunchAfterCrash)
        model.keepAwake = false
        await model.applying?.value
        model.autoResume = true
        model.autoResume = true
        #expect(ResilienceConfig.load(from: rig.root.paths.resilienceConfig) == ResilienceConfig(keepAwake: false, autoResume: true))
        #expect(rig.model().autoResume)
        #expect(model.problem == nil)
    }

    @Test func aSettingThatCannotBeSavedSaysSo() throws {
        let rig = try Rig()
        defer { rig.root.cleanUp() }
        let model = StudioResilience(
            url: URL(fileURLWithPath: "/nonexistent-mc/resilience.json"), runtime: nil, agent: nil, executable: nil,
            loginItem: nil, loginService: nil)
        model.autoResume = true
        #expect(model.problem == "Couldn’t save this setting.")
        #expect(!model.canRelaunch)
    }

    @Test func theRelaunchAgentReplacesTheLoginItemAndBack() throws {
        let rig = try Rig()
        defer { rig.root.cleanUp() }
        let model = rig.model()
        #expect(model.canRelaunch)
        model.relaunchAfterCrash = true
        #expect(rig.agent.isInstalled)
        #expect(rig.login.unregistrations == 1)
        #expect(model.startItem().detail.hasPrefix("The relaunch agent starts"))
        #expect(ResilienceConfig.load(from: rig.root.paths.resilienceConfig).relaunchAfterCrash)
        model.relaunchAfterCrash = false
        #expect(!rig.agent.isInstalled)
        #expect(rig.login.registrations == 1)
    }

    @Test func aRelaunchAgentThatCannotBeWrittenIsUndone() throws {
        let rig = try Rig()
        defer { rig.root.cleanUp() }
        let model = rig.model(executable: URL(fileURLWithPath: "/usr/bin/MissionControl"))
        #expect(!model.canRelaunch)
        model.relaunchAfterCrash = true
        #expect(!model.relaunchAfterCrash)
        #expect(model.problem == "Couldn’t add the relaunch agent: it needs the installed app.")
    }

    @Test func aRelaunchAgentThatCannotBeRemovedStays() throws {
        let rig = try Rig()
        defer {
            chmod(rig.agents.path, 0o755)
            rig.root.cleanUp()
        }
        let model = rig.model()
        model.relaunchAfterCrash = true
        chmod(rig.agents.path, 0o555)
        model.relaunchAfterCrash = false
        #expect(model.relaunchAfterCrash)
        #expect(model.problem == "Couldn’t remove the relaunch agent from ~/Library/LaunchAgents.")
    }

    @Test func anInstalledAgentFollowsTheRenamedExecutable() throws {
        let rig = try Rig()
        defer { rig.root.cleanUp() }
        let old = URL(fileURLWithPath: "/Applications/AI Mission Control.app/Contents/MacOS/MissionControl")
        try rig.agent.install(executable: old)
        try ResilienceConfig(relaunchAfterCrash: true).save(to: rig.root.paths.resilienceConfig)
        let model = rig.model()
        #expect(model.problem == nil)
        let plist = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: rig.agent.url), format: nil) as? [String: Any]
        #expect(plist?["ProgramArguments"] as? [String] == [Self.executable.path])
    }

    @Test func anAgentThatCannotBeRefreshedSaysSo() throws {
        let rig = try Rig()
        defer {
            chmod(rig.agents.path, 0o755)
            rig.root.cleanUp()
        }
        try rig.agent.install(executable: URL(fileURLWithPath: "/Applications/Old.app/Contents/MacOS/Old"))
        try ResilienceConfig(relaunchAfterCrash: true).save(to: rig.root.paths.resilienceConfig)
        chmod(rig.agents.path, 0o555)
        let model = rig.model()
        #expect(model.relaunchAfterCrash)
        #expect(model.problem == "Couldn’t update the relaunch agent in ~/Library/LaunchAgents.")
    }

    @Test func noAgentIsWrittenWhenNoneWasInstalled() throws {
        let rig = try Rig()
        defer { rig.root.cleanUp() }
        try ResilienceConfig(relaunchAfterCrash: true).save(to: rig.root.paths.resilienceConfig)
        _ = rig.model()
        #expect(!rig.agent.isInstalled)
    }

    @Test func checksReadinessOnTheHostAndHowTheAppStarts() async throws {
        let rig = try Rig()
        defer { rig.root.cleanUp() }
        let model = rig.model()
        #expect(model.combinedPowerFix == nil)
        await model.checkReadiness()
        let items = try #require(model.readiness)
        #expect(items.map(\.id).last == "loginItem")
        #expect(items.last?.state == .ok)
        #expect(model.combinedPowerFix == "sudo pmset -a sleep 0 womp 1")
        #expect(!model.isChecking)

        let bare = rig.model(runtime: false)
        await bare.checkReadiness()
        #expect(bare.readiness?.map(\.id) == ["loginItem"])
    }

    @Test func aSecondCheckWhileOneRunsIsIgnored() async throws {
        let rig = try Rig()
        defer { rig.root.cleanUp() }
        let runner = ReadinessRunner(hold: true)
        let model = StudioResilience(
            url: rig.root.paths.resilienceConfig,
            runtime: HostRuntime.fake(paths: rig.root.paths, hookBinary: nil, runner: runner, loginPath: nil, powerAssertions: NoPowerAssertions()),
            agent: nil, executable: nil, loginItem: nil, loginService: nil)
        let first = Task { await model.checkReadiness() }
        try #require(await eventually { model.isChecking })
        await model.checkReadiness()
        #expect(model.readiness == nil)
        runner.release()
        await first.value
        #expect(model.readiness?.count == 8)
    }

    @Test func theStartItemFollowsTheLoginItem() throws {
        let rig = try Rig()
        defer { rig.root.cleanUp() }
        let model = rig.model()
        #expect(model.startItem().state == .ok)
        rig.login.status = .requiresApproval
        #expect(model.startItem().state == .warning)
        #expect(model.startItem().fix?.hasPrefix("open ") == true)
        rig.login.status = .notRegistered
        #expect(model.startItem().detail.hasPrefix("Not a login item"))
        // Switched on, but the plist is gone: the login item is what counts.
        let stale = StudioResilience(
            url: rig.root.paths.resilienceConfig, runtime: nil, agent: rig.agent, executable: Self.executable,
            loginItem: nil, loginService: nil)
        try ResilienceConfig(relaunchAfterCrash: true).save(to: rig.root.paths.resilienceConfig)
        #expect(stale.startItem().state == .warning)
        let reloaded = StudioResilience(
            url: rig.root.paths.resilienceConfig, runtime: nil, agent: rig.agent, executable: Self.executable,
            loginItem: nil, loginService: nil)
        #expect(reloaded.relaunchAfterCrash)
        #expect(reloaded.startItem().state == .warning)
    }

    // MARK: The shell

    @Test func theStudioHasResilienceAndALaptopDoesNot() async throws {
        let rig = try ShellRig()
        rig.store.save(role: .both, clientConfig: nil)
        let shell = AppShell(environment: rig.environment())
        #expect(shell.resilience != nil)
        #expect(shell.resilience?.canRelaunch == false)
        shell.changeRole()
        #expect(shell.resilience == nil)
        await shell.shutdown()
    }

    /// The app names its relaunch agent from its bundle identifier; without one there is none.
    @Test func theRelaunchAgentIsNamedOnlyInABundle() {
        #expect(RelaunchAgent.standard(bundleIdentifier: nil, home: "/Users/me") == nil)
        #expect(RelaunchAgent.standard(bundleIdentifier: "a.b", home: "/Users/me") != nil)
    }
}

@MainActor
@Suite(.serialized) struct HostRuntimeResilienceTests {
    func runtime(_ root: HostRoot, assertions: NoPowerAssertions = NoPowerAssertions(), login: FakeLoginService? = nil, log: @escaping @Sendable (String) -> Void = { _ in }) -> HostRuntime {
        HostRuntime.fake(
            paths: root.paths, hookBinary: URL(fileURLWithPath: "/usr/bin/true"), runner: ReadinessRunner(), http: NoHTTP(),
            loginItem: login.map { LoginItem(service: $0, log: { _ in }) }, loginPath: nil,
            powerAssertions: assertions, bootTime: { Date(timeIntervalSince1970: 1_790_000_000) }, log: log)
    }

    @Test func marksTheRunAndItsCleanEnd() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let host = runtime(root)
        try await host.start()
        let marker = RunMarker(url: root.paths.runMarker, bootTime: { Date(timeIntervalSince1970: 1_790_000_000) })
        #expect(marker.previousCause() == .hostCrash)
        #expect(host.keepAwake != nil)
        await host.setKeepAwake(false)
        #expect(host.autoResume == nil)
        host.stop()
        #expect(marker.previousCause() == .clean)
        host.stop()
    }

    @Test func autoResumeAndTheRelaunchAgentFollowTheSettings() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        try ResilienceConfig(autoResume: true, relaunchAfterCrash: true).save(to: root.paths.resilienceConfig)
        let login = FakeLoginService(status: .enabled)
        let host = runtime(root, login: login)
        try await host.start()
        #expect(await host.autoResume?.value == 0)
        #expect(login.unregistrations == 1)
        #expect(login.registrations == 0)
        host.stop()
    }

    @Test func aCleanEndThatCannotBeRecordedIsLogged() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let lines = Mutex<[String]>([])
        let host = runtime(root, log: { line in lines.withLock { $0.append(line) } })
        try await host.start()
        try FileManager.default.removeItem(at: root.paths.runMarker)
        try FileManager.default.createDirectory(at: root.paths.runMarker, withIntermediateDirectories: false)
        host.stop()
        #expect(lines.withLock { $0 }.contains { $0.hasPrefix("host: could not record the clean quit") })
    }

    @Test func readinessUsesTheHostsRunner() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let items = await runtime(root).checkReadiness()
        #expect(items.first?.state == .warning)
        #expect(items.count == 7)
    }
}

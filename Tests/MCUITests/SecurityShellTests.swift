import AppKit
import Foundation
import MCAccess
import MCClient
import MCHost
import MCProtocol
import SnapshotTesting
import SwiftUI
import Synchronization
import Testing
@testable import MCUI

/// A shell in the client or Studio role with a fake authenticator and a temporary SSH setup.
@MainActor
final class SecurityRig {
    let shellRig: ShellRig
    let access: AccessRig
    let authenticator = FakeAuthenticator()
    let workspace = NotificationCenter()
    var activity: (@MainActor () -> Void)?

    init() throws {
        shellRig = try ShellRig()
        access = try AccessRig()
    }

    func shell(
        role: AppRole?, withAccess: Bool = true, model: AppModel = AppModel(),
        configure: (inout AppEnvironment) -> Void = { _ in }
    ) -> AppShell {
        switch role {
        case .client?: shellRig.store.save(role: .client, clientConfig: access.client)
        case let role?: shellRig.store.save(role: role, clientConfig: nil)
        case nil: break
        }
        var environment = shellRig.environment()
        environment.authenticator = authenticator
        environment.workspaceEvents = workspace
        environment.observeActivity = { [weak self] note in self?.activity = note }
        environment.fontFamilies = { SettingsViewTests.families }
        if withAccess {
            var files = access.environment
            // The shell's own defaults hold "use the app's key".
            files.keyPaths = access.keyPaths
            environment.access = files
        }
        configure(&environment)
        return AppShell(environment: environment, model: model)
    }
}

@MainActor
@Suite(.serialized)
struct SecurityShellTests {
    @Test func theLaptopLocksAtLaunchAndApprovalsGoThroughTheLock() async throws {
        let rig = try SecurityRig()
        let shell = rig.shell(role: .client)
        #expect(shell.lock.applies)
        #expect(shell.lock.isLocked)
        #expect(shell.model.approvalGate === shell.lock)
        #expect(shell.clientConfig == rig.access.client)
        #expect(shell.hostPaths == nil)

        await shell.lock.unlock()
        #expect(!shell.lock.isLocked)
        // Sleep, wake, the screen sleeping or another user taking the screen: locked again.
        for name in AppShell.lockingEvents {
            await shell.lock.unlock()
            rig.workspace.post(name: name, object: nil)
            #expect(shell.lock.isLocked, "\(name.rawValue)")
        }
        // Keys and clicks reach the lock's idle countdown.
        #expect(rig.activity != nil)
        rig.activity?()

        // Locked, the role cannot be changed (that would drop the lock).
        shell.changeRole()
        #expect(shell.phase == .running(.client))
        await shell.lock.unlock()
        shell.changeRole()
        #expect(shell.phase == .choosingRole)
        #expect(!shell.lock.applies)
        #expect(!shell.lock.isLocked)
        #expect(shell.model.approvalGate == nil)
        #expect(shell.access == nil)
        await shell.shutdown()
    }

    @Test func theStudioNeverLocks() async throws {
        let rig = try SecurityRig()
        let shell = rig.shell(role: .both)
        #expect(!shell.lock.applies)
        #expect(shell.model.approvalGate == nil)
        rig.workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(!shell.lock.isLocked)
        #expect(shell.hostPaths == rig.shellRig.root.paths)
        #expect(shell.clientConfig == nil)
        #expect(shell.access != nil)
        #expect(shell.terminalAccess == .personal)
        await shell.shutdown()
    }

    @Test func withoutASetupEnvironmentThereIsNoAssistantAndNoIdentity() async throws {
        let rig = try SecurityRig()
        let shell = rig.shell(role: .client, withAccess: false)
        #expect(shell.access == nil)
        #expect(shell.terminalAccess == .personal)
        #expect(await eventually { !rig.shellRig.launcher.launches.withLock { $0.isEmpty } })
        let arguments = try #require(rig.shellRig.launcher.launches.withLock { $0.first })
        #expect(!arguments.contains("-i"))
        await shell.shutdown()
        // No role yet: neither a Studio nor a host folder.
        let fresh = try SecurityRig().shell(role: nil)
        #expect(fresh.hostPaths == nil)
        #expect(fresh.clientConfig == nil)
    }

    @Test func theLaptopConnectsWithItsOwnKeyOnceSetUp() async throws {
        let rig = try SecurityRig()
        // Set the key up first, as the assistant would, in the shell's own defaults.
        let preferences = rig.shellRig.store.accessPreferences
        let setup = AccessSetup(environment: rig.access.environment, preferences: preferences, authenticator: FakeAuthenticator())
        await setup.generateKey()
        await setup.scanHost(rig.access.client.host)
        await setup.confirmHostKey()
        await setup.setUsesAppKey(true)

        let shell = rig.shell(role: .client)
        #expect(await eventually { !rig.shellRig.launcher.launches.withLock { $0.isEmpty } })
        let arguments = try #require(rig.shellRig.launcher.launches.withLock { $0.first })
        #expect(Array(arguments[1...2]) == ["-i", rig.access.keyPaths.privateKey.path])
        #expect(arguments.contains("IdentityAgent=none"))
        guard case .app(let identity) = shell.terminalAccess else {
            Issue.record("expected the app identity")
            return
        }
        #expect(identity.knownHostsPath == rig.access.keyPaths.knownHosts.path)
        #expect(shell.access?.usesAppKey == true)
        await shell.shutdown()
    }

    /// Each key has its own shared master; quitting closes the one of the key in use too.
    @Test func quittingClosesTheAppKeysMaster() async throws {
        let rig = try SecurityRig()
        let preferences = rig.shellRig.store.accessPreferences
        let setup = AccessSetup(environment: rig.access.environment, preferences: preferences, authenticator: FakeAuthenticator())
        await setup.generateKey()
        await setup.scanHost(rig.access.client.host)
        await setup.confirmHostKey()
        await setup.setUsesAppKey(true)
        let directory = "/private/tmp/mc-q-" + String(UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(atPath: directory) }

        let shell = rig.shell(role: .client) { environment in
            environment.sshControlDirectory = { try? SSHControlDirectory.prepare(candidates: [directory]) }
        }
        #expect(await eventually { !rig.shellRig.launcher.launches.withLock { $0.isEmpty } })
        let first = try #require(rig.shellRig.launcher.launches.withLock { $0.first })
        #expect(first.contains("ControlPath=" + directory + "/k-c-%C"))

        shell.prepareForTermination()
        let exits = rig.shellRig.launcher.launches.withLock { $0.filter { $0.contains("-O") && $0.contains("exit") } }
        #expect(exits.contains { $0.contains("ControlPath=" + directory + "/%C") })
        #expect(exits.contains { $0.contains("ControlPath=" + directory + "/k-%C") })
        await shell.shutdown()
    }

    /// Lock Now is a menu command; behind the lock the menu does nothing, not even ⌘↩'s
    /// jump to a waiting card.
    @Test func lockNowIsACommand() async throws {
        let rig = try SecurityRig()
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: Fixtures.decisions)))
        let shell = rig.shell(role: .client, model: model)
        let actions = CommandActions(shell: shell)
        #expect(!actions.canLock) // already locked
        // Locked: the Go menu does nothing (the app started on Home), nor does ⌘↩.
        actions.showSessions()
        #expect(shell.model.selection.area == .home)
        actions.jumpToApproval()
        #expect(shell.model.selection.area == .home)
        #expect(!model.isShowingSession)

        await shell.lock.unlock()
        #expect(actions.canLock)
        // Unlocked, ⌘↩ puts the keyboard on the waiting card in its session.
        actions.jumpToApproval()
        #expect(model.isShowingSession)
        #expect(model.selection.sessionId == Fixtures.decisions[0].sessionId)
        #expect(model.focus.current == .approval(Fixtures.decisions[0].id))
        actions.showSessions()
        #expect(shell.model.selection.area == .sessions)
        actions.lockNow()
        #expect(shell.lock.isLocked)
        await shell.shutdown()

        let studio = try SecurityRig().shell(role: .both)
        #expect(!CommandActions(shell: studio).canLock)
        await studio.shutdown()
    }

    /// An environment a test builds observes nothing and listens to no workspace.
    @Test func aTestEnvironmentObservesNothing() throws {
        let environment = try ShellRig().environment()
        #expect(environment.workspaceEvents !== NSWorkspace.shared.notificationCenter)
        #expect(environment.access == nil)
        environment.observeActivity({})
    }
}

final class LogBox: Sendable {
    let lines = Mutex<[String]>([])
}

@MainActor
@Suite(.serialized)
struct RelayRuntimeTests {
    /// A helper folder holding a stand-in `Octopod` and, optionally, `mc-relay`.
    func bundle(_ root: HostRoot, relay: Bool) throws -> URL {
        let directory = root.base.appendingPathComponent("bundle")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in relay ? ["Octopod", "mc-relay"] : ["Octopod"] {
            let file = directory.appendingPathComponent(name)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
            chmod(file.path, 0o755)
        }
        return directory
    }

    func runtime(_ root: HostRoot, helpers: URL, logged: LogBox) -> HostRuntime {
        HostRuntime.fake(
            paths: root.paths, helpers: helpers, runner: NoTmuxRunner(), http: NoHTTP(), loginPath: stubLoginPath(),
            log: { line in logged.lines.withLock { $0.append(line) } }
        )
    }

    @Test func theHostInstallsTheRelayAndListsItsClients() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let logged = LogBox()
        // The relay here is the real `mc-relay`, built next to the tests, so the host can
        // tell the process running its installed copy from every other one.
        let built = Bundle(for: LogBox.self).bundleURL.deletingLastPathComponent().appendingPathComponent("mc-relay")
        try #require(FileManager.default.isExecutableFile(atPath: built.path), "mc-relay is not built next to the tests")
        let helpers = try bundle(root, relay: true)
        let standIn = helpers.appendingPathComponent("mc-relay")
        try FileManager.default.removeItem(at: standIn)
        try FileManager.default.copyItem(at: built, to: standIn)
        let runtime = runtime(root, helpers: helpers, logged: logged)
        #expect(await runtime.clients().isEmpty) // not started
        try await runtime.start()
        defer { runtime.stop() }
        #expect(FileManager.default.isExecutableFile(atPath: root.paths.installedRelay.path))
        #expect(logged.lines.withLock { $0.contains("host: installed mc-relay at \(root.paths.installedRelay.path)") })

        // R1 G5-4: the same hello from any other process of this user (here: this one) is
        // refused, and names no device.
        let forged = try LocalSocketChannel(path: runtime.controlSocketPath)
        try await forged.write(LineCodec.encode(ClientMessage.relayHello(address: "100.64.0.7", keyFingerprint: nil)))
        var answers: [String] = []
        for try await line in forged.lines() { answers.append(String(decoding: line, as: UTF8.self)) }
        // One refusal, then the host hung up.
        #expect(answers.count == 1 && answers[0].contains("relay hello refused"))
        await forged.close()
        #expect(await runtime.clients().isEmpty)

        // What sshd does for the app's key: runs the installed relay, which says who connects.
        let relay = Process()
        relay.executableURL = root.paths.installedRelay
        relay.arguments = ["--socket", runtime.controlSocketPath]
        relay.environment = ["SSH_CONNECTION": "100.64.0.9 50000 100.64.0.1 22", "LLVM_PROFILE_FILE": "/dev/null"]
        let input = Pipe()
        relay.standardInput = input
        relay.standardOutput = Pipe()
        relay.standardError = Pipe()
        try relay.run()
        defer { relay.terminate() }
        var devices: [ClientDevice] = []
        // Polled as `eventually` polls: bounded by a count, so a busy machine stretches it.
        for _ in 0..<MainActorWait.polls where devices.isEmpty {
            devices = await runtime.clients()
            try await Task.sleep(for: MainActorWait.pause)
        }
        #expect(devices.map(\.address) == ["100.64.0.9"])
        try? input.fileHandleForWriting.close()
    }

    @Test func aBundleWithoutTheRelayStillHosts() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let logged = LogBox()
        let runtime = runtime(root, helpers: try bundle(root, relay: false), logged: logged)
        try await runtime.start()
        runtime.stop()
        #expect(logged.lines.withLock { $0.contains { $0.hasPrefix("host: SECURITY: could not install mc-relay (the app holds no mc-relay)") } })
        #expect(!FileManager.default.fileExists(atPath: root.paths.installedRelay.path))
    }

    /// SEC4: an older relay left from before is removed when this app cannot install its own,
    /// so the app's key reaches nothing rather than the old relay.
    @Test func anOldRelayIsRemovedWhenTheNewOneCannotBeInstalled() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let old = try bundle(root, relay: true).appendingPathComponent("mc-relay")
        try root.paths.installRelay(from: old)
        try FileManager.default.removeItem(at: old)
        #expect(FileManager.default.fileExists(atPath: root.paths.installedRelay.path))
        let logged = LogBox()
        let runtime = runtime(root, helpers: try bundle(root, relay: false), logged: logged)
        try await runtime.start()
        runtime.stop()
        #expect(logged.lines.withLock { $0.contains { $0.contains("removed the old copy") } })
        #expect(!FileManager.default.fileExists(atPath: root.paths.installedRelay.path))
    }

    /// The installed relay is the app's own copy already: nothing is installed and nothing logged.
    @Test func anUpToDateRelayIsLeftAloneAndNotLogged() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let helpers = try bundle(root, relay: true)
        try root.paths.installRelay(from: helpers.appendingPathComponent("mc-relay"))
        let logged = LogBox()
        let runtime = runtime(root, helpers: helpers, logged: logged)
        try await runtime.start()
        runtime.stop()
        #expect(FileManager.default.isExecutableFile(atPath: root.paths.installedRelay.path))
        #expect(!logged.lines.withLock { $0.contains { $0.contains("mc-relay") } })
    }

    @Test func aRelayThatCannotBeInstalledIsOnlyLogged() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        // Something else is where the relay goes.
        try FileManager.default.createDirectory(
            at: root.paths.installedRelay, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let logged = LogBox()
        let runtime = runtime(root, helpers: try bundle(root, relay: true), logged: logged)
        try await runtime.start()
        runtime.stop()
        #expect(logged.lines.withLock { $0.contains { $0.hasPrefix("host: SECURITY: could not install mc-relay") && $0.contains("could not remove") } })
    }

    @Test func theCoordinatorAsksItsHostForClients() async throws {
        let rig = try ShellRig()
        let shell = AppShell(environment: rig.environment())
        shell.setup.role = .both
        shell.choose()
        let coordinator = try #require(shell.coordinator)
        #expect(await eventually { shell.model.connection == .connected })
        #expect(await coordinator.hostClients().isEmpty)
        await shell.shutdown()

        let config = try #require(ClientConfig(host: "studio", socketPath: "/s/control.sock"))
        rig.store.save(role: .client, clientConfig: config)
        let laptop = AppShell(environment: rig.environment())
        #expect(await laptop.coordinator?.hostClients().isEmpty == true)
        await laptop.shutdown()
    }
}

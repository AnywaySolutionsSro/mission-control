import AppKit
import Foundation
import MCAccess
import MCClient
import MCHost
import MCProtocol
import Synchronization
import Testing
import UserNotifications
@testable import MCUI

/// Answers `ssh -G`, `ssh-keyscan` and `ssh-keygen` from a script. `ssh-keygen` writes a
/// fixed key pair, so fingerprints in snapshots never change.
final class ScriptedTools: ProcessRunning {
    static let appKey = SSHPublicKey(blob: Data([0, 0, 0, 11]) + Data("ssh-ed25519".utf8) + Data([0, 0, 0, 32]) + Data(repeating: 0x11, count: 32))!
    static let hostKey = SSHPublicKey(blob: Data([0, 0, 0, 11]) + Data("ssh-ed25519".utf8) + Data([0, 0, 0, 32]) + Data(repeating: 0x22, count: 32))!

    let fails = Mutex(false)
    let calls = Mutex<[[String]]>([])

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        calls.withLock { $0.append([executable.lastPathComponent] + args) }
        if fails.withLock({ $0 }) { return ProcessResult(status: 1, stdout: Data(), stderr: Data()) }
        switch executable.lastPathComponent {
        case "ssh-keygen":
            let path = args.last!
            FileManager.default.createFile(atPath: path, contents: Data("PRIVATE".utf8), attributes: [.posixPermissions: 0o600])
            try Data((Self.appKey.text + " ai-mission-control\n").utf8).write(to: URL(fileURLWithPath: path + ".pub"))
            return ProcessResult(status: 0, stdout: Data(), stderr: Data())
        case "ssh":
            return ProcessResult(status: 0, stdout: Data("hostname studio.tail1234.ts.net\nport 22\n".utf8), stderr: Data())
        default:
            return ProcessResult(status: 0, stdout: Data("studio.tail1234.ts.net \(Self.hostKey.text)\n".utf8), stderr: Data())
        }
    }
}

/// A temporary home for the key, a temporary `.ssh`, and a private pasteboard.
@MainActor
final class AccessRig {
    let base: URL
    let tools = ScriptedTools()
    let pasteboard = NSPasteboard.withUniqueName()
    let scratch = ScratchDefaults()
    /// Answers for the person at the Mac (G5-3 asks before weakening changes).
    let authenticator = FakeAuthenticator()

    init() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mc-acc-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    var keyPaths: AppKeyPaths { AppKeyPaths(appDirectory: base.appendingPathComponent("AI Mission Control")) }
    var installer: AuthorizedKeysInstaller {
        AuthorizedKeysInstaller(directory: base.appendingPathComponent(".ssh"), clock: { Date(timeIntervalSince1970: 1_800_000_000) })
    }
    var preferences: AccessPreferences { AccessPreferences(defaults: scratch.defaults) }

    var environment: AccessEnvironment {
        // Never the live key flags in tests: signing must not ask for Touch ID.
        AccessEnvironment(
            keyPaths: keyPaths, runner: tools, authorizedKeys: installer, pasteboard: pasteboard,
            presenceKeys: UIApprovalKey.store(keyPaths))
    }

    func setup(devices: [ClientDevice] = []) -> AccessSetup {
        AccessSetup(environment: environment, preferences: preferences, loadDevices: { devices }, authenticator: authenticator)
    }

    var client: ClientConfig {
        ClientConfig(host: "me@studio", socketPath: "/Users/me/Library/Application Support/MissionControl/control.sock")!
    }
}

@MainActor
struct AccessSetupTests {
    @Test func theLaptopGoesFromNoKeyToItsOwnPinnedKey() async throws {
        let rig = try AccessRig()
        let setup = rig.setup()
        #expect(setup.appKey == nil)
        #expect(setup.pinned == nil)
        #expect(!setup.canUseAppKey)
        #expect(setup.laptopLine(client: rig.client) == nil)
        // Not before the key and the pin exist.
        await setup.setUsesAppKey(true)
        #expect(!setup.usesAppKey)

        await setup.generateKey()
        #expect(setup.appKey == ScriptedTools.appKey)
        #expect(setup.notice == nil)

        await setup.scanHost(rig.client.host)
        #expect(setup.scanned?.fingerprint == ScriptedTools.hostKey.fingerprint)
        #expect(setup.pinned == nil)
        setup.discardScan()
        #expect(setup.scanned == nil)
        await setup.confirmHostKey() // nothing to confirm
        #expect(setup.pinned == nil)

        await setup.scanHost(rig.client.host)
        await setup.confirmHostKey()
        #expect(setup.scanned == nil)
        #expect(setup.pinned == ScannedHostKey(pattern: "studio.tail1234.ts.net", key: ScriptedTools.hostKey))
        #expect(setup.canUseAppKey)

        await setup.setUsesAppKey(true)
        #expect(setup.usesAppKey)
        #expect(rig.preferences.usesAppKey)
        // A fresh assistant reads it all back from disk.
        let again = rig.setup()
        #expect(again.appKey == ScriptedTools.appKey)
        #expect(again.pinned == setup.pinned)
        #expect(again.usesAppKey)
        await again.setUsesAppKey(false)
        #expect(!rig.preferences.usesAppKey)
    }

    @Test func theLaptopsLineNamesTheStudiosRelayNextToItsSocket() async throws {
        let rig = try AccessRig()
        let setup = rig.setup()
        await setup.generateKey()
        #expect(setup.laptopLine(client: nil) == nil)
        let line = try #require(setup.laptopLine(client: rig.client)).get()
        #expect(line.relayPath == "/Users/me/Library/Application Support/MissionControl/bin/mc-relay")
        #expect(line.socketPath == rig.client.socketPath)
        #expect(line.sources == AuthorizedKeyLine.tailscaleSources)
        #expect(line.allowsTerminal)
        #expect(line.forwarding == .none)

        setup.sourcesText = "192.168.1.0/24"
        setup.allowsTerminal = false
        setup.allowsForwarding = true
        let changed = try #require(setup.laptopLine(client: rig.client)).get()
        #expect(changed.text.hasPrefix("restrict,port-forwarding,permitopen=\"127.0.0.1:*\""))
        #expect(changed.text.contains("from=\"192.168.1.0/24\""))

        setup.sourcesText = "10.0.0.1\" no-pty"
        #expect(throws: AccessError.self) { try #require(setup.laptopLine(client: rig.client)).get() }
    }

    @Test func failuresBecomeANotice() async throws {
        let rig = try AccessRig()
        let setup = rig.setup()
        rig.tools.fails.withLock { $0 = true }
        await setup.generateKey()
        #expect(setup.notice == .problem("ssh-keygen could not make the key."))
        await setup.scanHost(rig.client.host)
        #expect(setup.notice == .problem("ssh could not resolve me@studio."))
        #expect(!setup.isWorking)
    }

    @Test func onlyOneStepRunsAtATime() async throws {
        let rig = try AccessRig()
        let setup = rig.setup()
        async let first: Void = setup.generateKey()
        async let second: Void = setup.generateKey()
        _ = await (first, second)
        #expect(rig.tools.calls.withLock { $0.count } == 1)
    }

    @Test func aBrokenKeyOrAnUnwritablePinIsReported() async throws {
        let rig = try AccessRig()
        let setup = rig.setup()
        await setup.generateKey()
        await setup.scanHost(rig.client.host)
        // The ssh folder is no longer private: the pin cannot be written there.
        chmod(rig.keyPaths.directory.path, 0o755)
        await setup.confirmHostKey()
        #expect(setup.notice == .problem("\(rig.keyPaths.directory.path) must be a private folder owned by you."))
        #expect(setup.pinned == nil)
        setup.refresh()
        #expect(setup.appKey == nil)
        #expect(setup.notice != nil)
    }

    @Test func theStudioTurnsAPastedKeyIntoALineAndInstallsItOnRequest() async throws {
        let rig = try AccessRig()
        let root = try HostRoot()
        defer { root.cleanUp() }
        let setup = rig.setup()
        #expect(setup.studioLine(paths: root.paths) == nil)

        setup.pastedKey = "  not a key  "
        #expect(setup.studioLine(paths: root.paths) == .failure(.invalid("That isn’t an Ed25519 public key (ssh-ed25519 AAAA…).")))

        setup.pastedKey = ScriptedTools.appKey.text + " ai-mission-control\n"
        let line = try #require(setup.studioLine(paths: root.paths)).get()
        #expect(line.relayPath == root.paths.installedRelay.path)
        #expect(line.socketPath == root.paths.controlSocket.path)
        // Nothing is written until the button is pressed.
        #expect(!FileManager.default.fileExists(atPath: rig.installer.file.path))

        setup.install(line)
        #expect(setup.notice == .installed(.installed))
        #expect(try String(contentsOf: rig.installer.file, encoding: .utf8) == line.text + "\n")
        setup.install(line)
        #expect(setup.notice == .installed(.alreadyInstalled))

        chmod(rig.installer.directory.path, 0o777)
        setup.install(line)
        #expect(setup.notice == .problem("\(rig.installer.directory.path) must be a private folder owned by you."))
    }

    @Test func copyingUsesThePasteboard() throws {
        let rig = try AccessRig()
        let setup = rig.setup()
        setup.copy("restrict ssh-ed25519 AAAA")
        #expect(rig.pasteboard.string(forType: .string) == "restrict ssh-ed25519 AAAA")
        #expect(setup.notice == .copied)
    }

    @Test func devicesComeFromTheHostWithRevokeGuidance() async throws {
        let rig = try AccessRig()
        let fingerprint = ScriptedTools.appKey.fingerprint
        let known = ClientDevice(address: "100.64.0.9", keyFingerprint: fingerprint, firstSeen: Fixtures.now, lastSeen: Fixtures.now, connections: 3)
        let other = ClientDevice(address: "100.64.0.20", keyFingerprint: nil, firstSeen: Fixtures.now, lastSeen: Fixtures.now, connections: 1)
        let setup = rig.setup(devices: [known, other])
        #expect(setup.devices.isEmpty)
        await setup.reloadDevices()
        #expect(setup.devices == [known, other])
        #expect(AccessSetup.revokeGuidance(for: known) == "To revoke: on this Mac, delete the line of ~/.ssh/authorized_keys that contains “--key \(fingerprint)”.")
        #expect(AccessSetup.revokeGuidance(for: other).contains("didn’t set up"))
        // The default loader knows no devices.
        let plain = AccessSetup(environment: rig.environment, preferences: rig.preferences, authenticator: FakeAuthenticator())
        await plain.reloadDevices()
        #expect(plain.devices.isEmpty)
    }

    @Test func theLiveEnvironmentPointsAtTheRealPlaces() {
        // Only paths are read: nothing is written outside temporary folders.
        let live = AccessEnvironment.live()
        #expect(live.keyPaths == .standard())
        #expect(live.authorizedKeys.file.path == NSHomeDirectory() + "/.ssh/authorized_keys")
        #expect(live.pasteboard === NSPasteboard.general)
    }
}

@MainActor
struct AppIdentityTests {
    @Test func theAppKeyIsUsedOnlyWhenTurnedOnAndComplete() async throws {
        let rig = try AccessRig()
        let provider = AppIdentityProvider(preferences: rig.preferences, paths: rig.keyPaths)
        #expect(try provider.identity() == nil)
        #expect(provider.terminalAccess == .personal)

        // Turned on without a key: refused, never a quiet fallback to the user's keys.
        rig.preferences.usesAppKey = true
        #expect(throws: AppIdentityError.unavailable) { try provider.identity() }
        #expect(provider.terminalAccess == .unavailable)

        let setup = rig.setup()
        await setup.generateKey()
        #expect(throws: AppIdentityError.unavailable) { try provider.identity() } // not pinned yet
        await setup.scanHost(rig.client.host)
        await setup.confirmHostKey()
        let identity = try #require(try provider.identity())
        #expect(identity.keyPath == rig.keyPaths.privateKey.path)
        #expect(identity.knownHostsPath == rig.keyPaths.knownHosts.path)
        #expect(provider.terminalAccess == .app(identity))
    }

    @Test func aRequiredButMissingAppKeyForwardsNoPort() async throws {
        let rig = try AccessRig()
        let provider = AppIdentityProvider(preferences: rig.preferences, paths: rig.keyPaths)
        rig.preferences.usesAppKey = true
        let forwarder = try #require(PortsModel.forwarder(role: .client, client: rig.client, identity: provider))
        let port = SessionPort(sessionId: "s-1", port: 4321, processName: "node", address: .loopbackV4)
        await #expect(throws: PortForwardError.identityUnavailable) { try await forwarder.open(port, exactLocalPort: false) }
        #expect(forwarder.forwards.isEmpty)
        // Set up: the port is forwarded through the relay (a loopback listener; no ssh runs
        // until something connects to it).
        let setup = rig.setup()
        await setup.generateKey()
        await setup.scanHost(rig.client.host)
        await setup.confirmHostKey()
        let local = try await forwarder.open(port, exactLocalPort: false)
        #expect(forwarder.forwards == [ForwardKey(port): local])
        forwarder.stopAll()
    }

    @Test func theConnectionRunsSSHWithTheIdentityOrNotAtAll() async throws {
        let rig = try AccessRig()
        let launcher = RecordingLauncher()
        let identity = try #require(SSHIdentity(keyPath: "/k/id", knownHostsPath: "/k/known_hosts"))
        let connection = ConnectionFactory.connection(to: .ssh(rig.client), launcher: launcher, identity: { identity })
        await connection.start()
        #expect(await until { launcher.launches.withLock { !$0.isEmpty } })
        await connection.stop()
        let arguments = try #require(launcher.launches.withLock { $0.first })
        #expect(Array(arguments[1...4]) == ["-i", "/k/id", "-o", "IdentitiesOnly=yes"])
        #expect(arguments.contains("UserKnownHostsFile=\"/k/known_hosts\""))
        #expect(arguments.contains("StrictHostKeyChecking=yes"))

        let refused = RecordingLauncher()
        let closed = ConnectionFactory.connection(to: .ssh(rig.client), launcher: refused, identity: { throw AppIdentityError.unavailable })
        await closed.start()
        var states = closed.states.makeAsyncIterator()
        _ = await states.next()
        #expect(await states.next() == .reconnecting(attempt: 1))
        await closed.stop()
        #expect(refused.launches.withLock { $0.isEmpty })
    }

    @Test func theTerminalAttachesWithTheIdentity() throws {
        let host = try #require(HostAddress("me@studio"))
        let identity = try #require(SSHIdentity(keyPath: "/k/id", knownHostsPath: "/k/known_hosts"))
        let system = TerminalSystem(variables: [:], isExecutable: { _ in false })
        let command = try TerminalCommand.attach(sessionName: "demo-1", host: host, system: system, access: .app(identity)).get()
        let remote = "PATH=/opt/homebrew/bin:/usr/local/bin:$PATH tmux -L mission-control attach -t '=demo-1'"
        #expect(command.arguments == ["-t"] + identity.options + ["--", "me@studio", remote])
        // Over the shared master, the app's key rides its own.
        let shared = SSHOptions(controlDirectory: nil)
        let multiplexed = try TerminalCommand.attach(
            sessionName: "demo-1", host: host, system: system, sshOptions: shared, access: .app(identity)).get()
        #expect(multiplexed.arguments == shared.with(identity: identity).arguments(host: host, remoteCommand: remote, tty: true))
        #expect(multiplexed.arguments.prefix(2) == ["-i", "/k/id"])
        #expect(TerminalCommand.attach(sessionName: "demo-1", host: host, system: system, access: .unavailable) == .failure(.keyUnavailable))
        #expect(TerminalPane.message(for: .keyUnavailable).contains("Settings › Security"))
        // On the Studio itself there is no ssh, so the identity plays no part.
        let local = TerminalSystem(variables: [:], isExecutable: { $0 == "/opt/homebrew/bin/tmux" })
        #expect(try TerminalCommand.attach(sessionName: "demo-1", host: nil, system: local, access: .unavailable).get().executable == "/opt/homebrew/bin/tmux")
    }
}

@MainActor
struct DeviceNotificationTests {
    static let device = ClientDevice(address: "100.64.0.9", keyFingerprint: nil, firstSeen: Fixtures.now, lastSeen: Fixtures.now, connections: 1)

    func router(_ center: FakeNotificationCenter, enabled: Bool = true, log: @escaping @MainActor (String) -> Void = { _ in }) -> NotificationRouter {
        NotificationRouter(center: center, model: AppModel(), isAppActive: { true }, onOpen: {}, isEnabled: { enabled }, log: log)
    }

    @Test func aNewDeviceIsNotifiedEvenWhileTheInboxIsInFront() async {
        let center = FakeNotificationCenter()
        await router(center).handle(.event(seq: 1, .clientConnected(Self.device)))
        #expect(center.added.count == 1)
        #expect(center.added.first?.identifier == "device-100.64.0.9|")
        #expect(center.added.first?.content.body == "A new device connected from 100.64.0.9. Review it in Settings › Security on the Studio.")
        #expect(center.added.first?.content.threadIdentifier == "devices")
    }

    @Test func notWhenNotificationsAreOffAndAFailureIsLogged() async {
        let quiet = FakeNotificationCenter()
        await router(quiet, enabled: false).handle(.event(seq: 1, .clientConnected(Self.device)))
        #expect(quiet.added.isEmpty)

        let failing = FakeNotificationCenter()
        failing.failAdd = true
        var logged: [String] = []
        await router(failing, log: { logged.append($0) }).handle(.event(seq: 1, .clientConnected(Self.device)))
        #expect(logged == ["notifications: posting failed"])
    }
}

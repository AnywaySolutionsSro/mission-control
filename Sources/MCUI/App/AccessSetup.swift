import AppKit
import Foundation
import MCAccess
import MCClient
import MCHost
import MCProtocol
import Observation

/// What the SSH setup takes from the machine, so tests use temporary folders and a
/// private pasteboard.
public struct AccessEnvironment {
    public var keyPaths: AppKeyPaths
    public var runner: any ProcessRunning
    /// The Studio's `authorized_keys`, written only by "Install on this Mac".
    public var authorizedKeys: AuthorizedKeysInstaller
    public var pasteboard: NSPasteboard
    /// The laptop's approval key in the Secure Enclave (W4-SEC2).
    public var presenceKeys: PresenceKeyStore

    public init(
        keyPaths: AppKeyPaths, runner: any ProcessRunning, authorizedKeys: AuthorizedKeysInstaller, pasteboard: NSPasteboard,
        presenceKeys: PresenceKeyStore? = nil
    ) {
        self.keyPaths = keyPaths
        self.runner = runner
        self.authorizedKeys = authorizedKeys
        self.pasteboard = pasteboard
        self.presenceKeys = presenceKeys ?? PresenceKeyStore(paths: keyPaths)
    }

    /// The app's own folder, the real tools, the user's `~/.ssh` and the general pasteboard.
    public static func live() -> AccessEnvironment {
        AccessEnvironment(
            keyPaths: .standard(), runner: SystemProcessRunner(), authorizedKeys: .standard(), pasteboard: .general
        )
    }
}

/// Whether the laptop connects with the app's own key, kept in `UserDefaults`.
public struct AccessPreferences: @unchecked Sendable {
    static let usesAppKeyKey = "MissionControl.access.usesAppKey"

    // UserDefaults is documented thread-safe.
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public var usesAppKey: Bool {
        get { defaults.bool(forKey: Self.usesAppKeyKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.usesAppKeyKey) }
    }
}

extension RoleStore {
    public var lockPreferences: LockPreferences { LockPreferences(defaults: defaults) }
    public var accessPreferences: AccessPreferences { AccessPreferences(defaults: defaults) }
}

public enum AppIdentityError: Error, Equatable, Sendable {
    /// "Use only the app's key" is on, but the key or the pinned host key is gone. The
    /// connection is refused rather than quietly made with the user's own keys.
    case unavailable
}

/// The identity ssh runs with, read again for every connection.
public struct AppIdentityProvider: Sendable {
    let preferences: AccessPreferences
    let store: AppKeyStore
    let pinner: HostKeyPinner

    public init(preferences: AccessPreferences, paths: AppKeyPaths) {
        self.preferences = preferences
        store = AppKeyStore(paths: paths)
        pinner = HostKeyPinner(paths: paths)
    }

    /// Nil while the app's key is not in use (ssh then uses the user's own setup).
    public func identity() throws(AppIdentityError) -> SSHIdentity? {
        guard preferences.usesAppKey else { return nil }
        guard store.isUsable, pinner.pinned() != nil,
              let identity = SSHIdentity(keyPath: store.paths.privateKey.path, knownHostsPath: store.paths.knownHosts.path)
        else { throw .unavailable }
        return identity
    }

    /// The same for the live terminal, which shows a message instead of connecting when
    /// the key is unavailable.
    public var terminalAccess: TerminalAccess {
        do {
            return try identity().map(TerminalAccess.app) ?? .personal
        } catch {
            return .unavailable
        }
    }
}

/// How the live terminal's ssh authenticates.
public enum TerminalAccess: Equatable, Sendable {
    /// The user's own ssh setup (the app's key is not in use).
    case personal
    case app(SSHIdentity)
    /// The app's key is required but missing: nothing may connect.
    case unavailable
}

/// The setup assistant's state, on both Macs.
///
/// Laptop: make the app's key, pin the Studio's host key after the user has compared its
/// fingerprint, show the `authorized_keys` line for the Studio, then switch the connection
/// to that key. Studio: turn a pasted public key into the same line and, only when the
/// user presses "Install on this Mac", add it to `~/.ssh/authorized_keys`; list the devices
/// that have connected.
@MainActor
@Observable
public final class AccessSetup {
    public enum Notice: Equatable, Sendable {
        case copied
        case installed(AuthorizedKeysInstaller.Outcome)
        case problem(String)
    }

    public private(set) var appKey: SSHPublicKey?
    /// The approval key's public half (`PresenceKeyText`), nil until made or on a Mac
    /// without a Secure Enclave: the line then names none, and the Studio refuses this
    /// laptop's sensitive requests.
    public private(set) var presenceKey: String?
    /// A host key fetched and waiting for the user to confirm its fingerprint.
    public private(set) var scanned: ScannedHostKey?
    public private(set) var pinned: ScannedHostKey?
    public private(set) var isWorking = false
    public private(set) var notice: Notice?
    public private(set) var usesAppKey: Bool
    public private(set) var devices: [ClientDevice] = []
    /// The laptop's public key, pasted on the Studio.
    public var pastedKey = ""
    /// `from=` networks, comma separated; empty allows any address.
    public var sourcesText = AuthorizedKeyLine.tailscaleSources.joined(separator: ", ")
    public var allowsTerminal = true
    public var allowsForwarding = false

    @ObservationIgnored private let environment: AccessEnvironment
    @ObservationIgnored private let preferences: AccessPreferences
    @ObservationIgnored private let store: AppKeyStore
    @ObservationIgnored private let pinner: HostKeyPinner
    @ObservationIgnored private let loadDevices: @MainActor () async -> [ClientDevice]
    /// Asked before a change that weakens the connection (G5-3): re-pinning the Studio, or
    /// going back to the user's own keys.
    @ObservationIgnored private let authenticator: any DeviceAuthenticating

    static let repinReason = "pin a different Studio host key"
    static let personalKeysReason = "stop using the app’s own key"
    static let notChanged = "Not changed: authentication is required."

    public init(
        environment: AccessEnvironment,
        preferences: AccessPreferences,
        loadDevices: @escaping @MainActor () async -> [ClientDevice] = { [] },
        authenticator: any DeviceAuthenticating
    ) {
        self.environment = environment
        self.preferences = preferences
        self.loadDevices = loadDevices
        self.authenticator = authenticator
        store = AppKeyStore(paths: environment.keyPaths, runner: environment.runner)
        pinner = HostKeyPinner(paths: environment.keyPaths, runner: environment.runner)
        usesAppKey = preferences.usesAppKey
        refresh()
    }

    /// Reads the key and the pinned host key from disk.
    public func refresh() {
        presenceKey = environment.presenceKeys.publicKeyText()
        do {
            appKey = try store.publicKey()
        } catch {
            appKey = nil
            notice = .problem(error.message)
        }
        pinned = pinner.pinned()
    }

    // MARK: Laptop

    public func generateKey() async {
        await work { () async throws(AccessError) in
            self.appKey = try await self.store.generate()
            // Without a Secure Enclave the line names no approval key (the Studio then refuses
            // this laptop's sensitive requests); the SSH key still works.
            self.presenceKey = try? self.environment.presenceKeys.generate()
        }
    }

    /// Fetches the Studio's host key; the user then compares `scanned.fingerprint`.
    public func scanHost(_ host: HostAddress) async {
        await work { () async throws(AccessError) in self.scanned = try await self.pinner.scan(host) }
    }

    /// "It Matches" (the view's action): pins the scanned key (`confirmHostKey`).
    public func requestConfirmHostKey() {
        Task { await confirmHostKey() }
    }

    /// The user confirmed the fingerprint: pin it. Replacing a pin already there needs the
    /// person at the Mac first: someone at an unlocked laptop could otherwise pin another host.
    @discardableResult
    public func confirmHostKey() async -> Bool {
        guard let scanned else { return false }
        if pinned != nil, !(await authenticator.authenticate(reason: Self.repinReason)) {
            notice = .problem(Self.notChanged)
            return false
        }
        do {
            try pinner.pin(scanned)
            pinned = scanned
            self.scanned = nil
            notice = nil
            return true
        } catch {
            notice = .problem(error.message)
            return false
        }
    }

    public func discardScan() {
        scanned = nil
    }

    /// The key is made and the Studio pinned: the connection may switch to it.
    public var canUseAppKey: Bool { appKey != nil && pinned != nil }

    /// The switch's setter (the view's binding): `setUsesAppKey`.
    public func requestUsesAppKey(_ on: Bool) {
        Task { await setUsesAppKey(on) }
    }

    /// Takes effect on the next (re)connection. Turning it off (back to the user's own keys,
    /// agent and `known_hosts`, without the pin or the relay) needs the person at the Mac.
    @discardableResult
    public func setUsesAppKey(_ on: Bool) async -> Bool {
        guard !on || canUseAppKey else { return false }
        if !on, usesAppKey, !(await authenticator.authenticate(reason: Self.personalKeysReason)) {
            notice = .problem(Self.notChanged)
            return false
        }
        usesAppKey = on
        preferences.usesAppKey = on
        return true
    }

    // MARK: The line

    public var forwarding: ForwardingAccess { allowsForwarding ? .anyLoopbackPort : .none }

    /// The line for the laptop's own key, with the Studio's paths taken from the control
    /// socket the laptop is configured with (`mc-relay` is installed next to it).
    public func laptopLine(client: ClientConfig?) -> Result<AuthorizedKeyLine, AccessError>? {
        guard let appKey, let client else { return nil }
        let root = URL(fileURLWithPath: client.socketPath).deletingLastPathComponent()
        return line(
            key: appKey, relay: root.appendingPathComponent("bin/mc-relay").path, socket: client.socketPath,
            presence: presenceKey)
    }

    /// The line for the pasted key, with this Mac's own paths.
    public func studioLine(paths: HostPaths) -> Result<AuthorizedKeyLine, AccessError>? {
        let pasted = Self.splitShared(pastedKey)
        guard !pasted.key.isEmpty else { return nil }
        guard let key = SSHPublicKey(line: pasted.key) else {
            return .failure(.invalid("That isn’t an Ed25519 public key (ssh-ed25519 AAAA…)."))
        }
        return line(key: key, relay: paths.installedRelay.path, socket: paths.controlSocket.path, presence: pasted.presence)
    }

    private func line(
        key: SSHPublicKey, relay: String, socket: String, presence: String?
    ) -> Result<AuthorizedKeyLine, AccessError> {
        Result { () throws(AccessError) in
            try AuthorizedKeyLine(
                key: key, relayPath: relay, socketPath: socket,
                sources: AuthorizedKeyLine.sources(from: sourcesText),
                allowsTerminal: allowsTerminal, forwarding: forwarding, presenceKey: presence
            )
        }
    }

    /// Marks the approval key in what the laptop shares for the Studio.
    static let presencePrefix = "mc-presence:"

    /// What "Copy Key" gives the Studio: the SSH public key and, when there is one, the
    /// approval key (`mc-presence:<key>`), which the Studio puts on the line.
    public var sharedKeyText: String? {
        guard let appKey else { return nil }
        return appKey.text + (presenceKey.map { " " + Self.presencePrefix + $0 } ?? "")
    }

    /// Splits pasted text into the SSH key line and the approval key, if it carries one.
    static func splitShared(_ text: String) -> (key: String, presence: String?) {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let presence = words.first { $0.hasPrefix(presencePrefix) }.map { String($0.dropFirst(presencePrefix.count)) }
        return (words.filter { !$0.hasPrefix(presencePrefix) }.joined(separator: " "), presence)
    }

    public func copy(_ text: String) {
        environment.pasteboard.clearContents()
        environment.pasteboard.setString(text, forType: .string)
        notice = .copied
    }

    /// "Install on this Mac": the only path that writes `authorized_keys`.
    public func install(_ line: AuthorizedKeyLine) {
        do {
            notice = .installed(try environment.authorizedKeys.install(line))
        } catch {
            notice = .problem(error.message)
        }
    }

    // MARK: Studio

    public func reloadDevices() async {
        devices = await loadDevices()
    }

    /// How to cut a device off: its key's line in `authorized_keys` on the Studio.
    public static func revokeGuidance(for device: ClientDevice) -> String {
        guard let fingerprint = device.keyFingerprint else {
            return "This device used a key AI Mission Control didn’t set up. Check ~/.ssh/authorized_keys on this Mac for keys you don’t recognise."
        }
        return "To revoke: on this Mac, delete the line of ~/.ssh/authorized_keys that contains “--key \(fingerprint)”."
    }

    private func work(_ body: @MainActor () async throws(AccessError) -> Void) async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            try await body()
            notice = nil
        } catch {
            notice = .problem(error.message)
        }
    }
}

import AppKit
import Foundation
import LocalAuthentication
import MCHost
import MCProtocol
import Observation

/// When approving needs Touch ID (or the Mac's password) first.
public enum ApprovalAuth: String, CaseIterable, Identifiable, Sendable {
    case off, dangerous, all

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .off: "Never"
        case .dangerous: "Dangerous only"
        case .all: "Every approval"
        }
    }
}

/// The lock's settings in `UserDefaults`, validated on load. They are preferences, not
/// secrets: the lock keeps someone at an unlocked, unattended laptop out of the app, and
/// the Studio's key restrictions are what limit a stolen key.
public struct LockPreferences: @unchecked Sendable {
    static let enabledKey = "MissionControl.lock.enabled"
    static let idleKey = "MissionControl.lock.idleMinutes"
    static let approvalKey = "MissionControl.lock.approvalAuth"
    public static let defaultIdleMinutes = 15
    public static let idleChoices = [1, 5, 15, 30, 60]

    // UserDefaults is documented thread-safe.
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// On unless turned off.
    public var isEnabled: Bool {
        get { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.enabledKey) }
    }

    public var idleMinutes: Int {
        get {
            let stored = defaults.object(forKey: Self.idleKey) as? Int
            return stored.flatMap { Self.idleChoices.contains($0) ? $0 : nil } ?? Self.defaultIdleMinutes
        }
        nonmutating set { defaults.set(newValue, forKey: Self.idleKey) }
    }

    public var approvalAuth: ApprovalAuth {
        get { defaults.string(forKey: Self.approvalKey).flatMap(ApprovalAuth.init(rawValue:)) ?? .dangerous }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.approvalKey) }
    }
}

/// Asks the person at the Mac to prove who they are. Tests answer for them.
@MainActor
public protocol DeviceAuthenticating {
    func authenticate(reason: String) async -> Bool
    /// Touch ID (or another biometric) is there and enrolled. Only then does the lock screen
    /// ask by itself; the prompt it starts is still `authenticate(reason:)`.
    func canUseBiometrics() -> Bool
}

/// The part of `LAContext` the app uses; `LAContext` conforms with its own methods.
public protocol LocalAuthContext {
    func canEvaluatePolicy(_ policy: LAPolicy, error: NSErrorPointer) -> Bool
    func evaluatePolicy(_ policy: LAPolicy, localizedReason: String) async throws -> Bool
}

extension LAContext: LocalAuthContext {}

/// Touch ID, Apple Watch or the account password (`deviceOwnerAuthentication`). Any
/// failure, cancellation or a Mac that cannot authenticate at all counts as "no".
public struct LocalDeviceAuthenticator: DeviceAuthenticating {
    private let makeContext: @MainActor () -> any LocalAuthContext

    /// A fresh `LAContext` for each prompt.
    public static let systemContext: @MainActor () -> any LocalAuthContext = { LAContext() }

    public init(makeContext: @escaping @MainActor () -> any LocalAuthContext = LocalDeviceAuthenticator.systemContext) {
        self.makeContext = makeContext
    }

    public func authenticate(reason: String) async -> Bool {
        let context = makeContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
        return await Self.evaluate(context, reason: reason)
    }

    /// Asks a fresh context only whether the biometric policy could be evaluated: no prompt.
    public func canUseBiometrics() -> Bool {
        makeContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    nonisolated static func evaluate(_ context: sending any LocalAuthContext, reason: String) async -> Bool {
        (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
}

/// Decides whether an approval may be sent now or needs the user to authenticate first.
@MainActor
public protocol ApprovalGate: AnyObject {
    func needsAuthentication(for record: DecisionRecord) -> Bool
    func authorize(_ record: DecisionRecord) async -> Bool
}

/// The laptop's app lock (G5).
///
/// While it applies (the client role) and is enabled, the app locks at launch, when the
/// Mac sleeps, wakes or its screen locks, and after `idleMinutes` without a key or click
/// in the app. Locked, the window and the menu bar show no session content, and nothing
/// can be approved until the user authenticates. Separately, `approvalAuth` asks for
/// authentication before an approval is sent: for dangerous requests, for all, or never.
///
/// The lock screen asks by itself (LOCK1): each lock but the user's own "Lock Octopod" arms
/// one prompt, which the lock screen (`lockScreenShown`) or the app coming to the front
/// (`appBecameActive`) starts, while the app is in front and Touch ID is there. A prompt that
/// fails or is cancelled is not asked again until the user leaves the app and comes back.
@MainActor
@Observable
public final class AppLock: ApprovalGate {
    static let unlockReason = "unlock Octopod"
    static let approveReason = "approve this request"
    static let settingsReason = "change the app lock"

    public private(set) var isLocked = false
    /// An authentication sheet is up.
    public private(set) var isAuthenticating = false
    /// The last unlock attempt failed or was cancelled.
    public private(set) var unlockFailed = false
    public private(set) var isEnabled: Bool
    public private(set) var idleMinutes: Int
    public private(set) var approvalAuth: ApprovalAuth
    /// True in the client role: on the Studio the lock and re-authentication do not apply.
    public private(set) var applies = false
    /// Counts the times the lock engaged, so the lock screen asks again for a new lock even
    /// while it is already up (`LockScreen`'s task is keyed on it).
    public private(set) var lockCount = 0

    @ObservationIgnored private let preferences: LockPreferences
    @ObservationIgnored private let authenticator: any DeviceAuthenticating
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private var lastActivity: Date
    @ObservationIgnored private let isAppActive: @MainActor () -> Bool
    /// The next lock screen or activation may prompt by itself.
    @ObservationIgnored private var promptArmed = false
    /// The app left the front while no prompt was up: the user went elsewhere.
    @ObservationIgnored private var leftApp = false

    /// `isAppActive` says whether the app is in front; the default (never) prompts nothing by itself.
    public init(
        preferences: LockPreferences, authenticator: any DeviceAuthenticating, now: @escaping @MainActor () -> Date = { Date() },
        isAppActive: @escaping @MainActor () -> Bool = { false }
    ) {
        self.preferences = preferences
        self.authenticator = authenticator
        self.now = now
        self.isAppActive = isAppActive
        isEnabled = preferences.isEnabled
        idleMinutes = preferences.idleMinutes
        approvalAuth = preferences.approvalAuth
        lastActivity = now()
    }

    // MARK: Events

    /// The client role started (launch): the lock applies from here and engages at once.
    public func activate() {
        applies = true
        lastActivity = now()
        lock()
    }

    /// The role stopped: nothing is locked while no client runs.
    public func deactivate() {
        applies = false
        isLocked = false
        unlockFailed = false
        promptArmed = false
    }

    /// Locks now (launch, sleep, wake, screen lock, idle). The lock screen then asks for Touch
    /// ID by itself, once.
    public func lock() {
        engage(armsPrompt: true)
    }

    /// The user's own "Lock Octopod": locks as `lock()` does, but asks nothing until the user
    /// clicks Unlock or comes back to the app after leaving it.
    public func lockNow() {
        guard canLockNow else { return }
        engage(armsPrompt: false)
        leftApp = false
    }

    /// "Lock Octopod" can be offered: the lock applies, is on, and is not engaged.
    public var canLockNow: Bool {
        applies && isEnabled && !isLocked
    }

    private func engage(armsPrompt: Bool) {
        guard applies, isEnabled else { return }
        isLocked = true
        unlockFailed = false
        promptArmed = armsPrompt
        lockCount += 1
    }

    // MARK: Asking by itself

    /// The lock screen appeared, or the lock engaged again under it.
    public func lockScreenShown() async {
        await promptIfArmed()
    }

    /// The app left the front. While a prompt is up that is the prompt's own doing, not the
    /// user leaving, and arms nothing.
    public func appResignedActive() {
        if !isAuthenticating { leftApp = true }
    }

    /// The app came to the front: after the user had left it, a locked app asks again.
    public func appBecameActive() async {
        if leftApp {
            leftApp = false
            promptArmed = isLocked
        }
        await promptIfArmed()
    }

    /// One prompt per arming, only while locked, in front, with Touch ID, and none up already.
    private func promptIfArmed() async {
        guard isLocked, promptArmed, !isAuthenticating, isAppActive(), authenticator.canUseBiometrics() else { return }
        promptArmed = false
        await attemptUnlock(notesFailure: false)
    }

    /// A key or click in the app: restarts the idle countdown.
    public func noteActivity() {
        lastActivity = now()
    }

    /// Locks once the app has been idle for `idleMinutes`.
    public func checkIdle() {
        guard !isLocked, now().timeIntervalSince(lastActivity) >= TimeInterval(idleMinutes * 60) else { return }
        lock()
    }

    /// Checks for idleness every `interval` until the task is cancelled.
    public func runIdleWatch(interval: Duration = .seconds(5)) async {
        while (try? await Task.sleep(for: interval)) != nil {
            checkIdle()
        }
    }

    /// Asks the user to authenticate and unlocks on success (the **Unlock** button). One
    /// prompt at a time.
    public func unlock() async {
        await attemptUnlock(notesFailure: true)
    }

    /// A success unlocks only the lock it was asked for: when the lock engaged again while the
    /// prompt was up (sleep, wake, idle), the new lock stays. `notesFailure` shows "That didn't
    /// work…" after a failure; the lock screen's own prompt (LOCK2) leaves the note as it was.
    private func attemptUnlock(notesFailure: Bool) async {
        guard isLocked, !isAuthenticating else { return }
        let asked = lockCount
        if await authenticate(Self.unlockReason) {
            guard lockCount == asked else { return }
            isLocked = false
            unlockFailed = false
        } else if notesFailure {
            unlockFailed = true
        }
    }

    private func authenticate(_ reason: String) async -> Bool {
        isAuthenticating = true
        defer { isAuthenticating = false }
        let passed = await authenticator.authenticate(reason: reason)
        if passed { lastActivity = now() }
        return passed
    }

    // MARK: Approvals

    /// A request the rules always send to the user (the always-escalate set), or one whose
    /// reason is unknown. Requests merely "not covered by rules" are ordinary.
    public static func isDangerous(_ record: DecisionRecord) -> Bool {
        record.ruleReason != HostEngine.undecidedReason
    }

    public func needsAuthentication(for record: DecisionRecord) -> Bool {
        guard applies else { return false }
        if isLocked { return true }
        switch approvalAuth {
        case .off: return false
        case .dangerous: return Self.isDangerous(record)
        case .all: return true
        }
    }

    /// Authenticates for one approval. Success while locked also unlocks. When the lock
    /// engaged again while the prompt was up (as in `attemptUnlock`), the new lock stays and
    /// the approval is not given.
    public func authorize(_ record: DecisionRecord) async -> Bool {
        guard !isAuthenticating else { return false }
        let asked = lockCount
        guard await authenticate(Self.approveReason), lockCount == asked else { return false }
        isLocked = false
        unlockFailed = false
        return true
    }

    // MARK: Settings

    /// Changes the lock's settings. While the lock applies and is on, any change (turning it
    /// off, a longer idle time, less re-authentication) needs authentication first, so the
    /// Settings window is no way around it. False when that was refused.
    @discardableResult
    public func update(isEnabled: Bool? = nil, idleMinutes: Int? = nil, approvalAuth: ApprovalAuth? = nil) async -> Bool {
        if applies, self.isEnabled {
            guard !isAuthenticating, await authenticate(Self.settingsReason) else { return false }
        }
        if let isEnabled {
            self.isEnabled = isEnabled
            preferences.isEnabled = isEnabled
            if !isEnabled { isLocked = false }
        }
        if let idleMinutes, LockPreferences.idleChoices.contains(idleMinutes) {
            self.idleMinutes = idleMinutes
            preferences.idleMinutes = idleMinutes
        }
        if let approvalAuth {
            self.approvalAuth = approvalAuth
            preferences.approvalAuth = approvalAuth
        }
        return true
    }
}

/// Reports keys and clicks inside the app, for the idle countdown.
@MainActor
public enum ActivityMonitor {
    static let events: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]

    public typealias AddMonitor = @MainActor (NSEvent.EventTypeMask, @escaping (NSEvent) -> NSEvent?) -> Any?

    /// Calls `note` for each such event, which is passed on untouched. `add` installs the
    /// monitor: the app passes AppKit's local event monitor.
    public static func install(_ note: @escaping @MainActor () -> Void, add: AddMonitor) {
        _ = add(events) { event in
            MainActor.assumeIsolated { note() }
            return event
        }
    }
}

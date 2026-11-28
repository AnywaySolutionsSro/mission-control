import AppKit
import Foundation
import LocalAuthentication
import MCHost
import MCProtocol
import Testing
@testable import MCUI

/// Answers for the person at the Mac, and can keep a prompt open.
@MainActor
final class FakeAuthenticator: DeviceAuthenticating {
    var passes = true
    var holds = false
    private(set) var reasons: [String] = []
    private var waiting: CheckedContinuation<Void, Never>?

    func authenticate(reason: String) async -> Bool {
        reasons.append(reason)
        if holds {
            await withCheckedContinuation { waiting = $0 }
        }
        return passes
    }

    var isPrompting: Bool { waiting != nil }

    func release() {
        waiting?.resume()
        waiting = nil
    }
}

/// A settable clock on the main actor.
@MainActor
final class LockClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
}

/// Lets tasks started by the code under test run, until `condition` holds.
@MainActor
func until(_ condition: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<2_000 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return condition()
}

struct FakeAuthContext: LocalAuthContext {
    var canEvaluate = true
    var outcome: Result<Bool, any Error> = .success(true)

    struct Cancelled: Error {}

    func canEvaluatePolicy(_ policy: LAPolicy, error: NSErrorPointer) -> Bool {
        policy == .deviceOwnerAuthentication && canEvaluate
    }

    func evaluatePolicy(_ policy: LAPolicy, localizedReason: String) async throws -> Bool {
        try outcome.get()
    }
}

func pendingRecord(_ n: Int, ruleReason: String?) -> DecisionRecord {
    DecisionRecord(
        id: Fixtures.id(n), sessionId: "s-7f3a", requestId: "r-\(n)", toolName: "Bash", headline: "Run tests",
        detail: "swift test", status: .pending, decidedBy: nil, reason: nil, createdAt: Fixtures.ago(60),
        decidedAt: nil, ruleReason: ruleReason
    )
}

@MainActor
struct LockPreferencesTests {
    let scratch = ScratchDefaults()

    @Test func theDefaultsAreLockedFifteenMinutesDangerousOnly() {
        let preferences = LockPreferences(defaults: scratch.defaults)
        #expect(preferences.isEnabled)
        #expect(preferences.idleMinutes == 15)
        #expect(preferences.approvalAuth == .dangerous)
    }

    @Test func valuesAreStoredAndValidatedOnLoad() {
        let preferences = LockPreferences(defaults: scratch.defaults)
        preferences.isEnabled = false
        preferences.idleMinutes = 5
        preferences.approvalAuth = .all
        #expect(!preferences.isEnabled)
        #expect(preferences.idleMinutes == 5)
        #expect(preferences.approvalAuth == .all)

        scratch.defaults.set(100_000, forKey: LockPreferences.idleKey)
        scratch.defaults.set("sometimes", forKey: LockPreferences.approvalKey)
        #expect(preferences.idleMinutes == 15)
        #expect(preferences.approvalAuth == .dangerous)
        #expect(RoleStore(defaults: scratch.defaults).lockPreferences.isEnabled == false)
    }

    @Test func approvalChoicesHaveTitles() {
        #expect(ApprovalAuth.allCases.map(\.title) == ["Never", "Dangerous only", "Every approval"])
        #expect(ApprovalAuth.allCases.map(\.id) == ["off", "dangerous", "all"])
    }
}

@MainActor
struct AppLockTests {
    let scratch = ScratchDefaults()
    let authenticator = FakeAuthenticator()
    let clock = LockClock()

    func makeLock() -> AppLock {
        AppLock(preferences: LockPreferences(defaults: scratch.defaults), authenticator: authenticator, now: { [clock] in clock.now })
    }

    @Test func nothingLocksUntilTheClientRoleStarts() {
        let lock = makeLock()
        #expect(!lock.applies)
        lock.lock()
        lock.checkIdle()
        #expect(!lock.isLocked)
        #expect(!lock.needsAuthentication(for: pendingRecord(1, ruleReason: "pushes to main")))
    }

    @Test func itLocksAtLaunchAndUnlocksWithAuthentication() async {
        let lock = makeLock()
        lock.activate()
        #expect(lock.applies)
        #expect(lock.isLocked)

        authenticator.passes = false
        await lock.unlock()
        #expect(lock.isLocked)
        #expect(lock.unlockFailed)

        authenticator.passes = true
        await lock.unlock()
        #expect(!lock.isLocked)
        #expect(!lock.unlockFailed)
        #expect(authenticator.reasons == ["unlock AI Mission Control", "unlock AI Mission Control"])

        // Unlocking what is not locked asks nothing.
        await lock.unlock()
        #expect(authenticator.reasons.count == 2)
    }

    @Test func onlyOnePromptAtATime() async {
        let lock = makeLock()
        lock.activate()
        authenticator.holds = true
        let first = Task { await lock.unlock() }
        #expect(await until { authenticator.isPrompting })
        #expect(lock.isAuthenticating)
        await lock.unlock()
        #expect(await !lock.authorize(pendingRecord(1, ruleReason: nil)))
        #expect(await !lock.update(isEnabled: false))
        #expect(authenticator.reasons.count == 1)
        authenticator.release()
        await first.value
        #expect(!lock.isLocked)
        #expect(!lock.isAuthenticating)
    }

    @Test func itLocksAfterTheIdleTimeUnlessThereIsActivity() async {
        let lock = makeLock()
        lock.activate()
        await lock.unlock()

        clock.now += 14 * 60
        lock.checkIdle()
        #expect(!lock.isLocked)
        lock.noteActivity()
        clock.now += 14 * 60
        lock.checkIdle()
        #expect(!lock.isLocked)
        clock.now += 60
        lock.checkIdle()
        #expect(lock.isLocked)
        // Already locked: nothing more to do.
        lock.checkIdle()
        #expect(lock.isLocked)
    }

    @Test func theIdleWatchLocksOnItsOwn() async {
        let lock = makeLock()
        lock.activate()
        await lock.unlock()
        clock.now += 16 * 60
        let watch = Task { await lock.runIdleWatch(interval: .milliseconds(1)) }
        #expect(await until { lock.isLocked })
        watch.cancel()
        await watch.value
    }

    @Test func sleepAndWakeLockAndLeavingTheRoleUnlocks() async {
        let lock = makeLock()
        lock.activate()
        await lock.unlock()
        lock.lock()
        #expect(lock.isLocked)
        lock.deactivate()
        #expect(!lock.isLocked)
        #expect(!lock.applies)
    }

    @Test func aDisabledLockNeverEngages() async {
        LockPreferences(defaults: scratch.defaults).isEnabled = false
        let lock = makeLock()
        lock.activate()
        #expect(!lock.isLocked)
        clock.now += 3_600
        lock.checkIdle()
        #expect(!lock.isLocked)
    }

    @Test func approvalsAskAgainByPolicy() async {
        let lock = makeLock()
        lock.activate()
        await lock.unlock()
        let dangerous = pendingRecord(1, ruleReason: "pushes to the default branch")
        let ordinary = pendingRecord(2, ruleReason: HostEngine.undecidedReason)
        let unknown = pendingRecord(3, ruleReason: nil)

        #expect(lock.approvalAuth == .dangerous)
        #expect(lock.needsAuthentication(for: dangerous))
        #expect(!lock.needsAuthentication(for: ordinary))
        // No reason given (an older host): treated as dangerous.
        #expect(lock.needsAuthentication(for: unknown))

        #expect(await lock.update(approvalAuth: .all))
        #expect(lock.needsAuthentication(for: ordinary))
        #expect(await lock.update(approvalAuth: .off))
        #expect(!lock.needsAuthentication(for: dangerous))

        // Locked, everything needs it, whatever the policy.
        lock.lock()
        #expect(lock.needsAuthentication(for: ordinary))
    }

    @Test func authorizingAnApprovalWhileLockedAlsoUnlocks() async {
        let lock = makeLock()
        lock.activate()
        authenticator.passes = false
        #expect(await !lock.authorize(pendingRecord(1, ruleReason: nil)))
        #expect(lock.isLocked)
        authenticator.passes = true
        #expect(await lock.authorize(pendingRecord(1, ruleReason: nil)))
        #expect(!lock.isLocked)
        #expect(authenticator.reasons.last == "approve this request")
    }

    @Test func changingTheLockNeedsAuthenticationWhileItIsOn() async {
        let lock = makeLock()
        lock.activate()
        authenticator.passes = false
        #expect(await !lock.update(isEnabled: false, idleMinutes: 60, approvalAuth: .off))
        #expect(lock.isEnabled)
        #expect(lock.idleMinutes == 15)
        #expect(lock.approvalAuth == .dangerous)

        authenticator.passes = true
        #expect(await lock.update(isEnabled: false, idleMinutes: 60))
        #expect(!lock.isEnabled)
        #expect(!lock.isLocked)
        #expect(lock.idleMinutes == 60)
        #expect(authenticator.reasons == ["change the app lock", "change the app lock"])
        let stored = LockPreferences(defaults: scratch.defaults)
        #expect(!stored.isEnabled)
        #expect(stored.idleMinutes == 60)

        // Off: turning it back on (or anything else) asks nothing, and odd values are ignored.
        #expect(await lock.update(isEnabled: true, idleMinutes: 7))
        #expect(lock.isEnabled)
        #expect(lock.idleMinutes == 60)
        #expect(authenticator.reasons.count == 2)
    }

    @Test func onTheStudioSettingsChangeWithoutAPrompt() async {
        let lock = makeLock()
        #expect(await lock.update(approvalAuth: .all))
        #expect(authenticator.reasons.isEmpty)
        #expect(LockPreferences(defaults: scratch.defaults).approvalAuth == .all)
    }
}

@MainActor
struct DeviceAuthenticatorTests {
    @Test func successFailureAndCancellation() async {
        #expect(await LocalDeviceAuthenticator(makeContext: { FakeAuthContext() }).authenticate(reason: "test"))
        #expect(await !LocalDeviceAuthenticator(makeContext: { FakeAuthContext(outcome: .success(false)) }).authenticate(reason: "test"))
        #expect(await !LocalDeviceAuthenticator(makeContext: { FakeAuthContext(outcome: .failure(FakeAuthContext.Cancelled())) }).authenticate(reason: "test"))
    }

    @Test func aMacThatCannotAuthenticateNeverPasses() async {
        #expect(await !LocalDeviceAuthenticator(makeContext: { FakeAuthContext(canEvaluate: false) }).authenticate(reason: "test"))
    }

    @Test func theSystemContextIsLocalAuthentication() {
        // Only constructed: evaluating it would put up a real Touch ID prompt.
        #expect(LocalDeviceAuthenticator.systemContext() is LAContext)
        _ = LocalDeviceAuthenticator()
    }
}

@MainActor
struct ActivityMonitorTests {
    @Test func keysAndClicksAreNotedAndPassedOn() throws {
        var noted = 0
        var handler: ((NSEvent) -> NSEvent?)?
        var mask: NSEvent.EventTypeMask?
        ActivityMonitor.install({ noted += 1 }, add: { events, callback in
            mask = events
            handler = callback
            return nil
        })
        #expect(mask == [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel])
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0
        ))
        #expect(handler?(event) === event)
        #expect(noted == 1)
    }

    @Test func theRealMonitorInstalls() {
        ActivityMonitor.install({})
    }
}

/// Approvals through the gate: nothing is sent before the user has authenticated.
@MainActor
struct ApprovalGateTests {
    let scratch = ScratchDefaults()
    let authenticator = FakeAuthenticator()
    let sent = SentMessages()

    func makeModel(_ records: [DecisionRecord]) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: records)))
        return model
    }

    func makeLock(unlocked: Bool = true) async -> AppLock {
        let lock = AppLock(preferences: LockPreferences(defaults: scratch.defaults), authenticator: authenticator)
        lock.activate()
        if unlocked { await lock.unlock() }
        return lock
    }

    @Test func aDangerousApprovalWaitsForAuthentication() async {
        let record = pendingRecord(1, ruleReason: "pushes to the default branch")
        let model = makeModel([record])
        let lock = await makeLock()
        model.approvalGate = lock
        authenticator.holds = true

        model.decide(id: record.id, verdict: .allow)
        #expect(await until { authenticator.isPrompting })
        #expect(sent.all.isEmpty)
        #expect(model.pending.map(\.id) == [record.id])
        // A second press while the prompt is up starts no second prompt.
        model.decide(id: record.id, verdict: .allow)
        #expect(authenticator.reasons.filter { $0 == "approve this request" }.count == 1)

        authenticator.release()
        #expect(await until { !sent.all.isEmpty })
        #expect(sent.all == [.decide(id: record.id, verdict: .allow, message: nil)])
        #expect(model.pending.isEmpty)
    }

    @Test func aRefusedAuthenticationSendsNothing() async {
        let record = pendingRecord(1, ruleReason: "deletes outside the project")
        let model = makeModel([record])
        let lock = await makeLock()
        model.approvalGate = lock
        authenticator.passes = false

        model.decide(id: record.id, verdict: .allow)
        #expect(await until { model.toast != nil })
        #expect(model.toast?.message == "Not approved: authentication is required.")
        #expect(sent.all.isEmpty)
        #expect(model.pending.map(\.id) == [record.id])

        // It can be tried again.
        authenticator.passes = true
        model.decide(id: record.id, verdict: .allow)
        #expect(await until { !sent.all.isEmpty })
    }

    @Test func ordinaryApprovalsAndEveryDenyGoStraightThrough() async {
        let ordinary = pendingRecord(1, ruleReason: HostEngine.undecidedReason)
        let dangerous = pendingRecord(2, ruleReason: "pushes to the default branch")
        let model = makeModel([ordinary, dangerous])
        let lock = await makeLock()
        model.approvalGate = lock
        let prompts = authenticator.reasons.count

        model.decide(id: ordinary.id, verdict: .allow)
        model.decide(id: dangerous.id, verdict: .deny)
        #expect(sent.all == [
            .decide(id: ordinary.id, verdict: .allow, message: nil),
            .decide(id: dangerous.id, verdict: .deny, message: nil),
        ])
        #expect(authenticator.reasons.count == prompts)
    }

    @Test func whileLockedEvenAnOrdinaryApprovalAuthenticates() async {
        let ordinary = pendingRecord(1, ruleReason: HostEngine.undecidedReason)
        let model = makeModel([ordinary])
        let lock = await makeLock(unlocked: false)
        model.approvalGate = lock

        model.decide(id: ordinary.id, verdict: .allow)
        #expect(sent.all.isEmpty)
        #expect(await until { !sent.all.isEmpty })
        #expect(authenticator.reasons == ["approve this request"])
        #expect(!lock.isLocked)
    }

    @Test func aNewDeviceShowsAToast() {
        let model = makeModel([])
        let device = ClientDevice(address: "100.64.0.9", keyFingerprint: nil, firstSeen: Fixtures.now, lastSeen: Fixtures.now, connections: 1)
        model.apply(.event(seq: 2, .clientConnected(device)))
        #expect(model.toast?.kind == .info)
        #expect(model.toast?.message == "A new device connected from 100.64.0.9. Review it in Settings › Security on the Studio.")
    }
}

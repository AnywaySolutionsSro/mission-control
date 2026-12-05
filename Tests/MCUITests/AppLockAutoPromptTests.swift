import Foundation
import LocalAuthentication
import Testing
@testable import MCUI

/// Whether the app is in front, as the lock asks it.
@MainActor
final class AppActivity {
    var isActive = true
}

/// The lock screen asks for Touch ID by itself (LOCK1): once per lock, and again only after
/// the owner comes back to the app. Never in a loop, never in the background.
@MainActor
struct AppLockAutoPromptTests {
    let scratch = ScratchDefaults()
    let authenticator = FakeAuthenticator()
    let activity = AppActivity()

    func makeLock() -> AppLock {
        AppLock(
            preferences: LockPreferences(defaults: scratch.defaults), authenticator: authenticator,
            isAppActive: { [activity] in activity.isActive })
    }

    @Test(.timeLimit(.minutes(15))) func theLockScreenAsksForTouchIDWhenItAppears() async {
        let lock = makeLock()
        lock.activate()
        await lock.lockScreenShown()
        #expect(authenticator.reasons == ["unlock Octopod"])
        #expect(!lock.isLocked)
    }

    @Test(.timeLimit(.minutes(15))) func appearingAndActivatingTogetherAskOnce() async {
        let lock = makeLock()
        lock.activate()
        authenticator.holds = true
        let shown = Task { await lock.lockScreenShown() }
        #expect(await until { authenticator.isPrompting })
        await lock.appBecameActive()
        await lock.lockScreenShown()
        #expect(authenticator.reasons.count == 1)
        authenticator.release()
        await shown.value
        #expect(!lock.isLocked)
        // Activation reported after the prompt ended asks nothing either.
        await lock.appBecameActive()
        #expect(authenticator.reasons.count == 1)
    }

    @Test(.timeLimit(.minutes(15))) func aCancelledPromptIsNotAskedAgainUntilTheOwnerComesBack() async {
        let lock = makeLock()
        lock.activate()
        authenticator.passes = false
        await lock.lockScreenShown()
        #expect(lock.isLocked)
        #expect(!lock.unlockFailed)
        // The same lock screen again, or an activation with no visit elsewhere: no prompt.
        await lock.lockScreenShown()
        await lock.appBecameActive()
        #expect(authenticator.reasons.count == 1)
        // The prompt's own window taking the app out of the front is not the owner leaving.
        authenticator.holds = true
        let click = Task { await lock.unlock() }
        #expect(await until { authenticator.isPrompting })
        lock.appResignedActive()
        authenticator.release()
        await click.value
        let afterClick = authenticator.reasons.count
        await lock.appBecameActive()
        #expect(authenticator.reasons.count == afterClick)
    }

    @Test(.timeLimit(.minutes(15))) func aLaterActivationAsksAgain() async {
        let lock = makeLock()
        lock.activate()
        authenticator.passes = false
        await lock.lockScreenShown()
        await lock.appBecameActive()
        #expect(authenticator.reasons.count == 1)

        // The owner went to another app and came back.
        lock.appResignedActive()
        authenticator.passes = true
        await lock.appBecameActive()
        #expect(authenticator.reasons.count == 2)
        #expect(!lock.isLocked)
    }

    @Test(.timeLimit(.minutes(15))) func inTheBackgroundNothingIsAskedUntilTheAppComesToTheFront() async {
        let lock = makeLock()
        activity.isActive = false
        lock.activate()
        await lock.lockScreenShown()
        #expect(authenticator.reasons.isEmpty)
        #expect(lock.isLocked)

        activity.isActive = true
        await lock.appBecameActive()
        #expect(authenticator.reasons == ["unlock Octopod"])
        #expect(!lock.isLocked)
    }

    @Test(.timeLimit(.minutes(15))) func withoutTouchIDNothingIsAskedByItself() async {
        let lock = makeLock()
        authenticator.biometrics = false
        lock.activate()
        await lock.lockScreenShown()
        lock.appResignedActive()
        await lock.appBecameActive()
        #expect(authenticator.reasons.isEmpty)
        #expect(lock.isLocked)
        // The button still works.
        await lock.unlock()
        #expect(!lock.isLocked)
    }

    @Test(.timeLimit(.minutes(15))) func theUnlockButtonStillWorksAfterACancel() async {
        let lock = makeLock()
        lock.activate()
        authenticator.passes = false
        await lock.lockScreenShown()
        authenticator.passes = true
        await lock.unlock()
        #expect(!lock.isLocked)
        #expect(!lock.unlockFailed)
        #expect(authenticator.reasons == ["unlock Octopod", "unlock Octopod"])
    }

    @Test(.timeLimit(.minutes(15))) func everyLockAsksOnceMoreAndBumpsTheLockCount() async {
        let lock = makeLock()
        lock.activate()
        let first = lock.lockCount
        await lock.lockScreenShown()
        #expect(!lock.isLocked)
        // Idle, sleep or the screen locking: the next lock screen asks again.
        lock.lock()
        #expect(lock.lockCount == first + 1)
        await lock.lockScreenShown()
        #expect(authenticator.reasons.count == 2)
        #expect(!lock.isLocked)
    }

    @Test(.timeLimit(.minutes(15))) func lockingByHandDoesNotAskAtOnce() async {
        let lock = makeLock()
        lock.activate()
        await lock.unlock()
        #expect(lock.canLockNow)
        lock.lockNow()
        #expect(lock.isLocked)
        #expect(!lock.canLockNow)
        await lock.lockScreenShown()
        await lock.appBecameActive()
        #expect(authenticator.reasons.count == 1)

        // A click asks, as ever; so does coming back to the app.
        authenticator.passes = false
        await lock.unlock()
        #expect(authenticator.reasons.count == 2)
        lock.appResignedActive()
        authenticator.passes = true
        await lock.appBecameActive()
        #expect(authenticator.reasons.count == 3)
        #expect(!lock.isLocked)
    }

    @Test(.timeLimit(.minutes(15))) func lockingByHandNeedsTheLockToApplyAndBeOn() async {
        let lock = makeLock()
        #expect(!lock.canLockNow)
        lock.lockNow()
        #expect(!lock.isLocked)
        LockPreferences(defaults: scratch.defaults).isEnabled = false
        let off = makeLock()
        off.activate()
        #expect(!off.canLockNow)
        off.lockNow()
        #expect(!off.isLocked)
    }

    @Test(.timeLimit(.minutes(15))) func leavingTheRoleForgetsAPendingPrompt() async {
        let lock = makeLock()
        activity.isActive = false
        lock.activate()
        lock.deactivate()
        activity.isActive = true
        lock.appResignedActive()
        await lock.appBecameActive()
        await lock.lockScreenShown()
        #expect(authenticator.reasons.isEmpty)
    }

    @Test(.timeLimit(.minutes(15))) func byDefaultTheAppCountsAsNotInFrontAndNothingIsAsked() async {
        let lock = AppLock(preferences: LockPreferences(defaults: scratch.defaults), authenticator: authenticator)
        lock.activate()
        await lock.lockScreenShown()
        #expect(authenticator.reasons.isEmpty)
        #expect(lock.isLocked)
    }

    @Test func theSystemAuthenticatorAsksTheBiometricPolicy() {
        #expect(LocalDeviceAuthenticator(makeContext: { FakeAuthContext() }).canUseBiometrics())
        #expect(!LocalDeviceAuthenticator(makeContext: { FakeAuthContext(biometrics: false) }).canUseBiometrics())
    }
}

/// LOCK2: an auto-prompt that fails stays quiet, and a success unlocks only its own lock.
@MainActor
struct AppLockPromptOutcomeTests {
    let scratch = ScratchDefaults()
    let authenticator = FakeAuthenticator()

    func makeLock() -> AppLock {
        AppLock(preferences: LockPreferences(defaults: scratch.defaults), authenticator: authenticator, isAppActive: { true })
    }

    @Test(.timeLimit(.minutes(15))) func aFailedAutoPromptShowsNoNoteButAFailedClickDoes() async {
        let lock = makeLock()
        lock.activate()
        authenticator.passes = false
        await lock.lockScreenShown()
        #expect(authenticator.reasons.count == 1)
        #expect(lock.isLocked)
        #expect(!lock.unlockFailed)
        await lock.unlock()
        #expect(lock.unlockFailed)
    }

    @Test(.timeLimit(.minutes(15))) func aFailedAutoPromptLeavesAnEarlierClicksNoteAsItWas() async {
        let lock = makeLock()
        lock.activate()
        authenticator.passes = false
        await lock.lockScreenShown()
        await lock.unlock()
        #expect(lock.unlockFailed)
        lock.appResignedActive()
        await lock.appBecameActive()
        #expect(authenticator.reasons.count == 3)
        #expect(lock.unlockFailed)
    }

    @Test(.timeLimit(.minutes(15))) func aSuccessDoesNotUnlockALockThatCameDuringThePrompt() async {
        let lock = makeLock()
        lock.activate()
        authenticator.holds = true
        let shown = Task { await lock.lockScreenShown() }
        #expect(await until { authenticator.isPrompting })
        // The Mac slept and woke while the prompt was up: a new lock.
        lock.lock()
        authenticator.release()
        await shown.value
        #expect(lock.isLocked)
        #expect(!lock.unlockFailed)
    }

    @Test(.timeLimit(.minutes(15))) func aClickedSuccessDoesNotUnlockALockThatCameDuringThePrompt() async {
        let lock = makeLock()
        lock.activate()
        authenticator.holds = true
        let click = Task { await lock.unlock() }
        #expect(await until { authenticator.isPrompting })
        lock.lock()
        authenticator.release()
        await click.value
        #expect(lock.isLocked)
        // The new lock's own prompt then unlocks.
        authenticator.holds = false
        await lock.unlock()
        #expect(!lock.isLocked)
    }

    @Test(.timeLimit(.minutes(15))) func anApprovalsSuccessDoesNotUnlockALockThatCameDuringThePrompt() async {
        let lock = makeLock()
        lock.activate()
        authenticator.holds = true
        let approval = Task { await lock.authorize(pendingRecord(1, ruleReason: nil)) }
        #expect(await until { authenticator.isPrompting })
        lock.lock()
        authenticator.release()
        #expect(await !approval.value)
        #expect(lock.isLocked)
    }
}

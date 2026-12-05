import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// "Lock Octopod" by hand (LOCK1): a key, a menu item, a palette row and a sidebar button,
/// offered only while the app lock applies and is on. It never asks for Touch ID at once.
@MainActor
struct LockActionTests {
    let scratch = ScratchDefaults()
    let authenticator = FakeAuthenticator()

    /// A model whose app lock applies and is unlocked; `enabled: false` turns the lock off.
    func lockedModel(enabled: Bool = true) async -> (AppModel, AppLock) {
        LockPreferences(defaults: scratch.defaults).isEnabled = enabled
        let lock = AppLock(preferences: LockPreferences(defaults: scratch.defaults), authenticator: authenticator, isAppActive: { true })
        lock.activate()
        await lock.unlock()
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.appLock = lock
        return (model, lock)
    }

    static let chord = KeyInput(key: "l", modifiers: [.control, .command])

    @Test func theKeyIsControlCommandLAndCollidesWithNothing() {
        #expect(ShortcutCatalog.hint(for: .lockApp) == "⌃⌘L")
        #expect(ShortcutCatalog.collisions.isEmpty)
        #expect(ShortcutCatalog.all.first { $0.intent == .lockApp }?.title == "Lock Octopod")
        #expect(KeyIntent.userActions.contains(.lockApp))
        #expect(SidebarLockButton.help == "Lock Octopod (⌃⌘L)")
    }

    @Test func theOverlayListsTheKeyOnlyWhereTheLockIsOffered() {
        #expect(!ShortcutCatalog.active(for: .sidebar, session: nil).contains { $0.intent == .lockApp })
        #expect(ShortcutCatalog.active(for: .sidebar, session: nil, appLock: true).contains { $0.intent == .lockApp })
    }

    @Test(.timeLimit(.minutes(15))) func theKeyLocksWithoutAskingForTouchID() async {
        let (model, lock) = await lockedModel()
        let prompts = authenticator.reasons.count
        #expect(model.canLockApp)
        #expect(model.activeShortcuts.contains { $0.intent == .lockApp })
        #expect(model.handle(Self.chord))
        #expect(lock.isLocked)
        #expect(!model.canLockApp)
        // The lock screen coming up asks nothing: the owner just chose to lock.
        await lock.lockScreenShown()
        #expect(authenticator.reasons.count == prompts)
        // Already locked: the key does nothing more.
        #expect(!model.perform(.lockApp))
    }

    @Test(.timeLimit(.minutes(15))) func theKeyLocksEvenWhileANewSessionIsBeingComposed() async {
        let (model, lock) = await lockedModel()
        model.beginNewSession()
        #expect(model.isComposingSession)
        #expect(model.perform(.lockApp))
        #expect(lock.isLocked)
    }

    @Test func withoutTheLockTheKeyIsNotOurs() {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        #expect(!model.canLockApp)
        #expect(!model.perform(.lockApp))
        #expect(!model.activeShortcuts.contains { $0.intent == .lockApp })
    }

    @Test(.timeLimit(.minutes(15))) func withTheLockTurnedOffNothingIsOffered() async {
        let (model, lock) = await lockedModel(enabled: false)
        #expect(!model.canLockApp)
        #expect(!model.perform(.lockApp))
        #expect(!lock.isLocked)
        model.togglePalette()
        model.setPaletteQuery("lock")
        #expect(!(model.palette?.rows.contains { $0.action == .lockApp } ?? true))
    }

    @Test(.timeLimit(.minutes(15))) func thePaletteOffersLockOctopodOnceTyped() async {
        let (model, lock) = await lockedModel()
        model.togglePalette()
        #expect(!(model.palette?.rows.contains { $0.action == .lockApp } ?? true))
        model.setPaletteQuery("lock oct")
        let rows = model.palette?.rows ?? []
        let index = rows.firstIndex { $0.action == .lockApp }
        #expect(index != nil)
        #expect(rows.first { $0.action == .lockApp }?.title == "Lock Octopod")
        #expect(rows.first { $0.action == .lockApp }?.keyHint == "⌃⌘L")
        model.choosePaletteRow(at: index)
        #expect(model.palette == nil)
        #expect(lock.isLocked)
    }

    @Test(.timeLimit(.minutes(15))) func theRowLocksOverASessionToo() async {
        let (model, lock) = await lockedModel()
        let id = Fixtures.sessions[0].id
        #expect(model.perform(.lockApp, sessionId: id))
        #expect(lock.isLocked)
        #expect(!model.perform(.lockApp, sessionId: id))
    }

    @Test(.timeLimit(.minutes(15))) func theSidebarButtonLocks() async {
        let (model, lock) = await lockedModel()
        SidebarLockButton(model: model, isExpanded: true).lock()
        #expect(lock.isLocked)
    }

    @Test(.timeLimit(.minutes(15))) func theMenuItemLocksWithoutAskingAndOnlyWhenOffered() async throws {
        let rig = try SecurityRig()
        let shell = rig.shell(role: .client) { $0.isAppActive = { true } }
        let actions = CommandActions(shell: shell)
        #expect(!actions.canLock)
        await shell.lock.unlock()
        #expect(actions.canLock)
        #expect(shell.model.canLockApp)
        let prompts = rig.authenticator.reasons.count
        actions.lockNow()
        #expect(shell.lock.isLocked)
        await shell.lock.lockScreenShown()
        #expect(rig.authenticator.reasons.count == prompts)
        await shell.shutdown()
    }

    @Test(.timeLimit(.minutes(15))) func theShellAsksWhenTheAppComesToTheFront() async throws {
        let rig = try SecurityRig()
        let shell = rig.shell(role: .client) { $0.isAppActive = { true } }
        let events = rig.shellRig.appEvents
        // Locked at launch: the app coming to the front asks once.
        events.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(await until { !shell.lock.isLocked })
        #expect(rig.authenticator.reasons == ["unlock Octopod"])

        // Locked by hand, then the owner goes elsewhere and comes back: it asks again.
        shell.lock.lockNow()
        events.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await shell.lock.appBecameActive()
        #expect(rig.authenticator.reasons.count == 1)
        events.post(name: NSApplication.didResignActiveNotification, object: nil)
        events.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(await until { !shell.lock.isLocked })
        #expect(rig.authenticator.reasons.count == 2)
        await shell.shutdown()
    }
}

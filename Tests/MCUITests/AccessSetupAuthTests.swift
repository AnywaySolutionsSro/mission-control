import Foundation
import MCAccess
import MCProtocol
import Testing
@testable import MCUI

/// W4-SEC2 (R1 G5-3): a person at an unlocked laptop cannot quietly weaken the connection:
/// pinning a different Studio host key, or going back to their own keys (no pin, no relay),
/// needs Touch ID or the password first.
@MainActor
struct AccessSetupAuthTests {
    /// A laptop with its key made, the Studio pinned and the app's key in use.
    private func pinnedSetup(_ rig: AccessRig) async -> AccessSetup {
        let setup = rig.setup()
        await setup.generateKey()
        await setup.scanHost(rig.client.host)
        #expect(await setup.confirmHostKey())
        #expect(await setup.setUsesAppKey(true))
        #expect(rig.authenticator.reasons.isEmpty)
        return setup
    }

    @Test func rePinningAnotherHostKeyIsRefusedWithoutAuthentication() async throws {
        let rig = try AccessRig()
        let setup = await pinnedSetup(rig)
        let pinned = setup.pinned
        await setup.scanHost(rig.client.host)
        rig.authenticator.passes = false
        #expect(await !setup.confirmHostKey())
        #expect(setup.pinned == pinned)
        #expect(setup.scanned != nil)
        #expect(setup.notice == .problem(AccessSetup.notChanged))
        #expect(rig.authenticator.reasons == [AccessSetup.repinReason])
        rig.authenticator.passes = true
        #expect(await setup.confirmHostKey())
        #expect(setup.scanned == nil)
    }

    @Test func turningTheAppKeyOffIsRefusedWithoutAuthentication() async throws {
        let rig = try AccessRig()
        let setup = await pinnedSetup(rig)
        rig.authenticator.passes = false
        #expect(await !setup.setUsesAppKey(false))
        #expect(setup.usesAppKey && rig.preferences.usesAppKey)
        #expect(setup.notice == .problem(AccessSetup.notChanged))
        #expect(rig.authenticator.reasons == [AccessSetup.personalKeysReason])
        // Turning it off with the person there works; "off" while already off asks nothing.
        rig.authenticator.passes = true
        #expect(await setup.setUsesAppKey(false))
        #expect(!rig.preferences.usesAppKey)
        #expect(await setup.setUsesAppKey(false))
        #expect(rig.authenticator.reasons.count == 2)
    }

    @Test func theViewsActionsRunTheChecks() async throws {
        let rig = try AccessRig()
        let setup = await pinnedSetup(rig)
        rig.authenticator.passes = false
        setup.requestUsesAppKey(false)
        #expect(await until { rig.authenticator.reasons.count == 1 })
        await setup.scanHost(rig.client.host)
        setup.requestConfirmHostKey()
        #expect(await until { rig.authenticator.reasons.count == 2 })
        #expect(setup.usesAppKey)
    }
}

import Foundation
import MCUpdate
import Testing
@testable import MCUI

/// Records checks; `canCheck` is what the menu item sees.
@MainActor
final class FakeUpdater: Updater {
    var canCheckForUpdates = true
    var automaticallyChecksForUpdates = true
    var hasPostponedUpdate = false
    var checks = 0
    var installs = 0

    func checkForUpdates() {
        checks += 1
    }

    func installPostponedUpdate() {
        installs += 1
    }
}

@MainActor
@Suite(.serialized)
struct UpdateWiringTests {
    @Test func theNoticeCountsPendingDecisionsOnlyWhereTheHostRuns() {
        #expect(AppShell.updateNotice(phase: .running(.both), pending: 3)
            == "3 decisions are pending — they will survive the restart.")
        #expect(AppShell.updateNotice(phase: .running(.host), pending: 1)
            == "1 decision is pending — it will survive the restart.")
        #expect(AppShell.updateNotice(phase: .running(.both), pending: 0) == nil)
        #expect(AppShell.updateNotice(phase: .running(.client), pending: 3) == nil)
        #expect(AppShell.updateNotice(phase: .choosingRole, pending: 3) == nil)
        #expect(AppShell.updateNotice(phase: .failed("x"), pending: 3) == nil)
    }

    @Test func theShellMakesTheUpdaterWithItsOwnNotice() throws {
        let rig = try ShellRig()
        let fake = FakeUpdater()
        var notices: [@MainActor () -> String?] = []
        let shell = AppShell(environment: rig.environment(makeUpdater: { notice in
            notices.append(notice)
            return fake
        }))
        #expect(shell.updater === fake)
        #expect(notices.count == 1)
        #expect(notices[0]() == nil) // still choosing a role
    }

    @Test func theNoticeIsDroppedWithTheShell() throws {
        let rig = try ShellRig()
        var notice: (@MainActor () -> String?)?
        _ = AppShell(environment: rig.environment(makeUpdater: { made in
            notice = made
            return nil
        }))
        #expect(notice?() == nil)
    }

    @Test func checkForUpdatesUsesTheUpdater() throws {
        let rig = try ShellRig()
        let fake = FakeUpdater()
        let shell = AppShell(environment: rig.environment(makeUpdater: { _ in fake }))
        let actions = CommandActions(shell: shell)
        #expect(actions.canCheckForUpdates)
        actions.checkForUpdates()
        #expect(fake.checks == 1)
        fake.canCheckForUpdates = false
        #expect(!actions.canCheckForUpdates)
        _ = AppCommands(shell: shell).body
    }

    @Test func withoutAnUpdaterTheMenuItemIsOff() throws {
        let rig = try ShellRig()
        let shell = AppShell(environment: rig.environment())
        #expect(shell.updater == nil)
        let actions = CommandActions(shell: shell)
        #expect(!actions.canCheckForUpdates)
        actions.checkForUpdates()
        #expect(!actions.hasPostponedUpdate)
        actions.installPostponedUpdate()
    }

    @Test func aPostponedUpdateCanBeInstalledFromTheMenu() throws {
        let rig = try ShellRig()
        let fake = FakeUpdater()
        let shell = AppShell(environment: rig.environment(makeUpdater: { _ in fake }))
        let actions = CommandActions(shell: shell)
        #expect(!actions.hasPostponedUpdate)
        _ = AppCommands(shell: shell).body
        fake.hasPostponedUpdate = true
        #expect(actions.hasPostponedUpdate)
        _ = AppCommands(shell: shell).body
        actions.installPostponedUpdate()
        #expect(fake.installs == 1)
    }

    @Test func theVersionLabelShowsOnlyAWellFormedVersion() {
        #expect(AppVersion.label(info: ["CFBundleShortVersionString": "1.00.00"]) == "AI Mission Control 1.00.00")
        #expect(AppVersion.label(info: ["CFBundleShortVersionString": "12.03.10"]) == "AI Mission Control 12.03.10")
        #expect(AppVersion.label(info: ["CFBundleShortVersionString": "01.00.00"]) == "AI Mission Control (development build)")
        #expect(AppVersion.label(info: ["CFBundleShortVersionString": "00.00.00"]) == "AI Mission Control (development build)")
        #expect(AppVersion.label(info: ["CFBundleShortVersionString": "0.00.00"]) == "AI Mission Control 0.00.00")
        #expect(AppVersion.label(info: nil) == "AI Mission Control (development build)")
        #expect(AppVersion.label(info: [:]) == "AI Mission Control (development build)")
        #expect(AppVersion.label(info: ["CFBundleShortVersionString": 1]) == "AI Mission Control (development build)")
        #expect(AppVersion.label(info: ["CFBundleShortVersionString": "1.0"]) == "AI Mission Control (development build)")
        #expect(AppVersion.label(info: ["CFBundleShortVersionString": "1.00.00\u{202E}x"]) == "AI Mission Control (development build)")
    }

    @Test func theShellShowsTheEnvironmentsVersion() throws {
        let rig = try ShellRig()
        let shell = AppShell(environment: rig.environment(version: "AI Mission Control 2.01.00"))
        #expect(shell.versionLabel == "AI Mission Control 2.01.00")
        #expect(AppShell(environment: rig.environment()).versionLabel == "AI Mission Control (development build)")
    }
}

import AppKit
import Foundation
import MCAccess
import MCHost
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// The lock screen, the setup assistant and the Studio's security page, dark and light.
@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct SecurityViewTests {
    static let lockSize = CGSize(width: 760, height: 560)
    static let tallSettings = CGSize(width: SettingsView.size.width, height: 1_180)

    func render(_ view: some View, size: CGSize = SettingsView.size) {
        #expect(renderPNG(NSHostingController(rootView: view), size: size) != nil)
    }

    /// A laptop whose assistant has made its key and pinned the Studio.
    func readyLaptop(_ rig: SecurityRig) async -> AppShell {
        let shell = rig.shell(role: .client)
        await shell.lock.unlock()
        let access = shell.access!
        await access.generateKey()
        await access.scanHost(rig.access.client.host)
        await access.confirmHostKey()
        return shell
    }

    // MARK: Lock screen

    @Test func lockScreen() async throws {
        let rig = try SecurityRig()
        let shell = rig.shell(role: .client)
        #expect(shell.lock.isLocked)
        assertAppearances(of: ShellView(shell: shell), size: Self.lockSize, named: "lock-screen")
        await shell.shutdown()
    }

    /// R1 G5-3: Settings is behind the same lock as the main window. Locked, it shows the
    /// lock screen and none of its pages: not the key switch, not the pinned host key.
    @Test func settingsShowNothingButTheLockScreenWhileLocked() async throws {
        let rig = try SecurityRig()
        let shell = rig.shell(role: .client)
        #expect(shell.lock.isLocked)
        for section in [SettingsSection.general, .security] {
            assertAppearances(of: SettingsView(shell: shell, section: section), size: SettingsView.size, named: "settings-locked")
        }
        await shell.lock.unlock()
        #expect(!shell.lock.isLocked)
        render(SettingsView(shell: shell, section: .security))
        await shell.shutdown()
    }

    @Test func theLockScreenUnlocksAndSaysWhenItCouldNot() async throws {
        let rig = try SecurityRig()
        let shell = rig.shell(role: .client)
        let screen = LockScreen(lock: shell.lock)
        rig.authenticator.passes = false
        screen.unlock()
        #expect(await until { shell.lock.unlockFailed })
        render(screen, size: Self.lockSize)
        #expect(LockScreen.buttonTitle(isAuthenticating: true) == "Waiting for you…")
        #expect(LockScreen.buttonTitle(isAuthenticating: false) == "Unlock")

        rig.authenticator.passes = true
        screen.unlock()
        #expect(await until { !shell.lock.isLocked })
        // Unlocked, the window shows the app again.
        render(ShellView(shell: shell), size: SnapshotSize.window)
        await shell.shutdown()
    }

    @Test func theMenuBarShowsNoCommandsWhileLocked() async throws {
        let rig = try SecurityRig()
        let shell = rig.shell(role: .client)
        let model = Models.typical()
        assertAppearances(
            of: MenuBarView(model: model, lock: shell.lock, onOpen: {}), size: SnapshotSize.menuBar, named: "menu-bar-locked")
        await shell.lock.unlock()
        render(MenuBarView(model: model, lock: shell.lock, onOpen: {}), size: SnapshotSize.menuBar)
        await shell.shutdown()
    }

    // MARK: Setup assistant (laptop)

    @Test func setupAssistant() async throws {
        let rig = try SecurityRig()
        let shell = await readyLaptop(rig)
        await shell.access?.setUsesAppKey(true)
        // The page itself, at its full height (the Settings window scrolls it).
        let page = SecuritySettingsPage(shell: shell)
            .padding(Metrics.xxl)
            .background { Backdrop(isWaiting: false) }
        assertAppearances(of: page, size: CGSize(width: 640, height: 1_100), named: "settings-security-laptop")
        render(SettingsView(shell: shell, section: .security))
        await shell.shutdown()
    }

    @Test func theAssistantsEarlierStepsRender() async throws {
        let rig = try SecurityRig()
        let shell = rig.shell(role: .client)
        await shell.lock.unlock()
        let access = try #require(shell.access)
        let card = LaptopKeyCard(access: access, client: shell.clientConfig)
        // Nothing yet.
        render(SecuritySettingsPage(shell: shell), size: Self.tallSettings)
        render(LaptopKeyCard(access: access, client: nil))

        card.copyKey() // no key yet: nothing to copy
        #expect(access.notice == nil)
        card.generate()
        #expect(await until { access.appKey != nil })
        card.copyKey()
        // The SSH key and the approval key (W4-SEC2), for the Studio.
        #expect(rig.access.pasteboard.string(forType: .string) == access.sharedKeyText)
        #expect(access.sharedKeyText?.hasPrefix(ScriptedTools.appKey.text + " mc-presence:") == true)
        card.scan()
        #expect(await until { access.scanned != nil })
        // The fingerprint to compare, with forwarding on and no networks: both warnings.
        access.allowsForwarding = true
        access.sourcesText = ""
        render(SecuritySettingsPage(shell: shell), size: Self.tallSettings)
        // A bad network list shows why there is no line.
        access.sourcesText = "\"quoted\""
        render(card)
        // Without a Studio there is nothing to scan.
        LaptopKeyCard(access: access, client: nil).scan()
        await shell.shutdown()
    }

    @Test func theLockSettingsAskBeforeChanging() async throws {
        let rig = try SecurityRig()
        let shell = rig.shell(role: .client)
        await shell.lock.unlock()
        let card = AppLockCard(lock: shell.lock)
        card.setIdle(5)
        #expect(await until { shell.lock.idleMinutes == 5 })
        card.setApproval(.all)
        #expect(await until { shell.lock.approvalAuth == .all })
        card.setEnabled(false)
        #expect(await until { !shell.lock.isEnabled })
        #expect(rig.authenticator.reasons.filter { $0 == "change the app lock" }.count == 3)
        render(card)
        #expect(AppLockCard.idleTitle(1) == "1 minute")
        #expect(AppLockCard.idleTitle(15) == "15 minutes")
        await shell.shutdown()
    }

    // MARK: Studio

    static let devices = [
        ClientDevice(
            address: "100.101.102.103", keyFingerprint: ScriptedTools.appKey.fingerprint,
            firstSeen: Date(timeIntervalSince1970: 1_800_000_000), lastSeen: Date(timeIntervalSince1970: 1_800_014_400), connections: 42
        ),
        ClientDevice(
            address: "fd7a:115c:a1e0::9", keyFingerprint: nil,
            firstSeen: Date(timeIntervalSince1970: 1_800_014_400), lastSeen: Date(timeIntervalSince1970: 1_800_014_400), connections: 1
        ),
    ]

    @Test func studioSecurity() async throws {
        let rig = try SecurityRig()
        let shell = rig.shell(role: .both)
        let paths = HostPaths(root: URL(fileURLWithPath: "/Users/me/Library/Application Support/MissionControl"))
        let access = rig.access.setup(devices: Self.devices)
        access.pastedKey = ScriptedTools.appKey.text
        await access.reloadDevices()
        let page = VStack(alignment: .leading, spacing: Metrics.xl) {
            AuthorizeLaptopCard(access: access, paths: paths)
            DevicesCard(access: access)
        }
        .padding(Metrics.xxl)
        .background { Backdrop(isWaiting: false) }
        assertAppearances(of: page, size: CGSize(width: 620, height: 900), named: "settings-security-studio")
        await shell.shutdown()
    }

    @Test func theStudioPageInstallsCopiesAndReloads() async throws {
        let rig = try SecurityRig()
        let shell = rig.shell(role: .both)
        #expect(await eventually { shell.model.connection == .connected })
        let access = try #require(shell.access)
        let paths = try #require(shell.hostPaths)
        // The whole page, empty.
        render(SettingsView(shell: shell, section: .security), size: Self.tallSettings)

        access.pastedKey = ScriptedTools.appKey.text
        let line = try #require(access.studioLine(paths: paths))
        let result = LineResult(access: access, line: line, canInstall: true)
        render(result)
        let installed = try line.get()
        LineActions(access: access, line: installed).install()
        #expect(try String(contentsOf: rig.access.installer.file, encoding: .utf8) == installed.text + "\n")
        render(AuthorizeLaptopCard(access: access, paths: paths))

        let devices = DevicesCard(access: access)
        devices.reload()
        try await Task.sleep(for: .milliseconds(20))
        #expect(access.devices.isEmpty)
        render(devices)
        #expect(DeviceRow.summary(Self.devices[1]).hasPrefix("1 connection · last "))
        #expect(DeviceRow.summary(Self.devices[0]).hasPrefix("42 connections · last "))
        await shell.shutdown()
    }

    @Test func buttonsRunTheirActions() async throws {
        let rig = try SecurityRig()
        let shell = await readyLaptop(rig)
        let access = try #require(shell.access)
        let line = try #require(access.laptopLine(client: shell.clientConfig)).get()
        let actions = LineActions(access: access, line: line)
        actions.copyLine()
        #expect(rig.access.pasteboard.string(forType: .string) == line.text)
        actions.copyCommand()
        #expect(rig.access.pasteboard.string(forType: .string) == line.appendCommand)
        #expect(access.notice == .copied)
        actions.install()
        #expect(access.notice == .installed(.installed))
        #expect(rig.access.installer.contains(line.key))
        await shell.shutdown()
    }

    @Test func everyNoticeHasItsLine() {
        let notices: [AccessSetup.Notice] = [
            .copied, .installed(.installed), .installed(.replaced), .installed(.alreadyInstalled), .problem("Couldn’t write it."),
        ]
        #expect(notices.map { NoticeLine.describe($0).text } == [
            "Copied.",
            "Added to ~/.ssh/authorized_keys on this Mac.",
            "Replaced this key’s earlier line. The old file was kept as a backup next to it.",
            "This exact line is already installed.",
            "Couldn’t write it.",
        ])
        for notice in notices {
            render(NoticeLine(notice: notice))
        }
        render(NoticeLine(notice: nil))
    }

    @Test func withoutARoleThePageSaysSo() throws {
        let rig = try SecurityRig()
        let shell = rig.shell(role: nil)
        render(SettingsView(shell: shell, section: .security))
        #expect(SettingsSection.security.title == "Security")
        #expect(SettingsSection.security.symbol == "lock.shield")
    }
}

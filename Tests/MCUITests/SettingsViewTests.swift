import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// The Settings window, each page in dark and light.
@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct SettingsViewTests {
    static let families = ["Andale Mono", "Courier New", "Menlo", "Monaco", "PT Mono", "SF Mono"]

    /// A shell with fixed font families and, for the Studio, a running host.
    func shell(_ rig: ShellRig, role: AppRole? = nil, updater: FakeUpdater? = nil) throws -> AppShell {
        switch role {
        case .client?:
            let config = try #require(ClientConfig(host: "me@studio.local", socketPath: "/Users/me/control.sock"))
            rig.store.save(role: .client, clientConfig: config)
        case let role?:
            rig.store.save(role: role, clientConfig: nil)
        case nil:
            break
        }
        var environment = rig.environment()
        if let updater {
            environment.makeUpdater = { _ in updater }
        }
        environment.fontFamilies = { Self.families }
        environment.home = rig.root.base.path
        // Never the system's Touch ID prompt: a laptop's lock is opened by a stand-in.
        environment.authenticator = FakeAuthenticator()
        return AppShell(environment: environment)
    }

    /// Waits until the Studio's host has started and the app is connected to it, so nothing
    /// the start changes lands between the dark and the light render (the snapshot library
    /// runs the main run loop while it compares).
    func settle(_ shell: AppShell) async {
        #expect(await eventually { shell.model.connection == .connected })
    }

    /// Renders without comparing (for states whose content is machine specific).
    func render(_ view: some View) {
        let root = view
        let controller = NSHostingController(rootView: root)
        #expect(renderPNG(controller, size: SettingsView.size) != nil)
    }

    // MARK: Snapshots

    @Test func general() async throws {
        let rig = try ShellRig()
        let shell = try shell(rig, role: .both)
        await settle(shell)
        assertAppearances(of: SettingsView(shell: shell), size: SettingsView.size, named: "settings-general")
        await shell.shutdown()
    }

    @Test func terminal() throws {
        let rig = try ShellRig()
        let shell = try shell(rig)
        assertAppearances(of: SettingsView(shell: shell, section: .terminal), size: SettingsView.size, named: "settings-terminal")
    }

    @Test func notificationsOnTheStudio() async throws {
        let rig = try ShellRig()
        let shell = try shell(rig, role: .both)
        let host = try #require(shell.hostSettings)
        await settle(shell)
        host.load()
        host.draft?.ntfyEnabled = true
        host.draft?.ntfyTopic = "mc-7k2p9qxv4m3t8w5r6y1z0abcdefghij"
        assertAppearances(of: SettingsView(shell: shell, section: .notifications), size: SettingsView.size, named: "settings-notifications")
        await shell.shutdown()
    }

    @Test func projects() async throws {
        let rig = try ShellRig()
        let shell = try shell(rig, role: .both)
        let host = try #require(shell.hostSettings)
        await settle(shell)
        host.load()
        host.draft?.projectRoots = ["~/code", "~/clients/atelier", "/Volumes/Work/src"]
        assertAppearances(of: SettingsView(shell: shell, section: .projects), size: SettingsView.size, named: "settings-projects")
        await shell.shutdown()
    }

    @Test func updates() throws {
        let rig = try ShellRig()
        let shell = try shell(rig, updater: FakeUpdater())
        assertAppearances(of: SettingsView(shell: shell, section: .updates), size: SettingsView.size, named: "settings-updates")
    }

    // MARK: Other states, rendered

    @Test func aLaptopShowsNoHostSettings() async throws {
        let rig = try ShellRig()
        let shell = try shell(rig, role: .client)
        // A laptop starts locked, and Settings is behind the lock.
        await shell.lock.unlock()
        #expect(!shell.lock.isLocked)
        #expect(SettingsSection.available(hostsHere: false) == [
            .general, .agents, .security, .terminal, .notifications, .supervisor, .updates,
        ])
        render(SettingsView(shell: shell, section: .projects)) // falls back to General
        render(SettingsView(shell: shell, section: .notifications))
        render(SettingsView(shell: shell, section: .updates)) // no updater
    }

    @Test func hostStatesRender() async throws {
        let rig = try ShellRig()
        let shell = try shell(rig, role: .both)
        let host = try #require(shell.hostSettings)
        // Not loaded yet, then a missing file.
        render(ProjectSettingsPage(host: host, git: shell.model.git))
        try FileManager.default.removeItem(at: rig.root.paths.config)
        render(NotificationSettingsPage(settings: shell.settings, host: host))
        #expect(host.loadProblem != nil)
        await shell.shutdown()
    }

    @Test func emptyProjectsAndAMissingFontRender() async throws {
        let rig = try ShellRig()
        rig.store.preferences.terminalFont = TerminalFont(family: "Gone Mono", size: 14)
        let shell = try shell(rig, role: .both)
        let host = try #require(shell.hostSettings)
        host.load()
        host.draft?.projectRoots = []
        render(ProjectSettingsPage(host: host, git: shell.model.git))
        #expect(!shell.settings.isFontFamilyInstalled)
        render(TerminalSettingsPage(settings: shell.settings))
        await shell.shutdown()
    }

    @Test func beforeARoleIsChosenTheSummarySaysSo() throws {
        let rig = try ShellRig()
        let shell = try shell(rig)
        #expect(shell.role == nil)
        render(GeneralSettingsPage(shell: shell, settings: shell.settings))
    }

    @Test func theSaveBarDescribesEveryState() {
        #expect(HostSaveBar.line(problem: "bad", hasChanges: true, status: nil).text == "bad")
        #expect(HostSaveBar.line(problem: nil, hasChanges: true, status: .applied).text.hasPrefix("Unsaved changes"))
        #expect(HostSaveBar.line(problem: nil, hasChanges: false, status: .applied).text == "Saved and applied to the running host.")
        #expect(HostSaveBar.line(problem: nil, hasChanges: false, status: .savedForNextStart).text == "Saved. Applies when the host next starts.")
        #expect(HostSaveBar.line(problem: nil, hasChanges: false, status: .failed("disk full")).text == "disk full")
        #expect(HostSaveBar.line(problem: nil, hasChanges: false, status: nil).text.hasPrefix("Stored in the host’s private config"))
    }

    @Test func theRoleSummaryWordsEveryRole() {
        #expect(RoleSummary.choice(for: nil) == nil)
        #expect(RoleSummary.choice(for: .host)?.role == .both)
        #expect(RoleSummary.choice(for: .both)?.role == .both)
        #expect(RoleSummary.choice(for: .client)?.role == .client)
        #expect(RoleSummary.detail(role: nil, studio: nil) == "Pick one in the main window.")
        #expect(RoleSummary.detail(role: .client, studio: HostAddress("me@studio")) == "Connected over ssh to me@studio.")
        #expect(RoleSummary.detail(role: .client, studio: nil) == "Connected over ssh to your Studio.")
        #expect(RoleSummary.detail(role: .both, studio: nil).hasPrefix("Sessions"))
    }

    // MARK: Actions

    @Test func controlsChangeTheSettings() async throws {
        let rig = try ShellRig()
        let fake = FakeUpdater()
        let shell = try shell(rig, role: .both, updater: fake)
        var section = SettingsSection.general
        let binding = Binding(get: { section }, set: { section = $0 })
        SettingsSidebarItem(section: .terminal, selection: binding, isSelected: false).select()
        #expect(section == .terminal)

        var appearance = AppearanceChoice.system
        ChoiceOption(title: "Dark", symbol: "moon.fill", choice: AppearanceChoice.dark, selection: Binding(get: { appearance }, set: { appearance = $0 })).select()
        #expect(appearance == .dark)

        FontFamilyRow(settings: shell.settings, family: "Menlo", isSelected: false).select()
        #expect(shell.settings.terminalFont.family == "Menlo")

        let host = try #require(shell.hostSettings)
        host.load()
        host.draft?.projectRoots = ["~/a", "~/b"]
        ProjectRootRow(host: host, root: "~/a").remove()
        #expect(host.draft?.projectRoots == ["~/b"])
        ProjectRootsCard(host: host, roots: ["~/b"]).pick()

        #expect(await eventually { shell.model.connection == .connected })
        HostSaveBar(host: host).save()
        #expect(await eventually { host.status == .applied })

        RoleSummary(shell: shell).changeRole()
        #expect(shell.phase == .choosingRole)
        #expect(rig.activations == 1)
        await shell.shutdown()
    }

    @Test func theShellViewCarriesTheTerminalFont() async throws {
        let rig = try ShellRig()
        rig.store.save(role: .both, clientConfig: nil)
        let shell = try shell(rig)
        shell.settings.setFontFamily("Menlo")
        render(ShellView(shell: shell))
        await shell.shutdown()
    }
}

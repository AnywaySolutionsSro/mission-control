import AppKit
import Foundation
import MCClient
import MCHost
import MCProtocol
import MCUpdate
import Testing
@testable import MCUI

@MainActor
struct AppPreferencesTests {
    let scratch = ScratchDefaults()

    var preferences: AppPreferences { AppPreferences(defaults: scratch.defaults) }

    @Test func defaultsAreSystemNotificationsOnAndMonaco12() {
        #expect(preferences.appearance == .system)
        #expect(preferences.showsNotifications)
        #expect(preferences.terminalFont == .standard)
        #expect(TerminalFont.standard == TerminalFont(family: "Monaco", size: 12))
    }

    @Test func valuesRoundTrip() {
        preferences.appearance = .light
        preferences.showsNotifications = false
        preferences.terminalFont = TerminalFont(family: "Menlo", size: 15)
        #expect(preferences.appearance == .light)
        #expect(!preferences.showsNotifications)
        #expect(preferences.terminalFont == TerminalFont(family: "Menlo", size: 15))
    }

    @Test func storedGarbageReadsAsTheDefault() {
        scratch.defaults.set("sepia", forKey: AppPreferences.appearanceKey)
        scratch.defaults.set("yes", forKey: AppPreferences.notificationsKey)
        scratch.defaults.set("Bad\u{0}Font", forKey: AppPreferences.fontFamilyKey)
        scratch.defaults.set(400.0, forKey: AppPreferences.fontSizeKey)
        #expect(preferences.appearance == .system)
        #expect(preferences.showsNotifications)
        #expect(preferences.terminalFont == TerminalFont(family: "Monaco", size: 24))
        scratch.defaults.set("big", forKey: AppPreferences.fontSizeKey)
        #expect(preferences.terminalFont.size == 12)
    }

    @Test func theRoleStoreSharesItsDefaults() {
        let store = RoleStore(defaults: scratch.defaults)
        store.preferences.appearance = .dark
        #expect(preferences.appearance == .dark)
    }

    @Test func appearanceChoices() {
        #expect(AppearanceChoice.allCases.map(\.title) == ["System", "Dark", "Light"])
        #expect(AppearanceChoice.allCases.map(\.id) == ["system", "dark", "light"])
        #expect(Set(AppearanceChoice.allCases.map(\.symbol)).count == 3)
        #expect(AppearanceChoice.system.appearance == nil)
        #expect(AppearanceChoice.dark.appearance?.name == .darkAqua)
        #expect(AppearanceChoice.light.appearance?.name == .aqua)
    }
}

@MainActor
struct TerminalFontTests {
    @Test func sizesAreRoundedAndClamped() {
        #expect(TerminalFont(family: "Monaco", size: 3).size == 9)
        #expect(TerminalFont(family: "Monaco", size: 99).size == 24)
        #expect(TerminalFont(family: "Monaco", size: 13.4).size == 13)
        #expect(TerminalFont(family: "Monaco", size: .nan).size == 12)
        #expect(TerminalFont(family: "Monaco", size: .infinity).size == 12)
    }

    @Test func implausibleFamiliesBecomeTheDefault() {
        #expect(TerminalFont(family: "  Menlo ", size: 12).family == "Menlo")
        #expect(TerminalFont(family: "", size: 12).family == "Monaco")
        #expect(TerminalFont(family: "a\nb", size: 12).family == "Monaco")
        #expect(TerminalFont(family: String(repeating: "x", count: 129), size: 12).family == "Monaco")
    }

    @Test func anInstalledFamilyResolvesToItsFace() throws {
        let font = TerminalFont(family: "Menlo", size: 14).resolve()
        #expect(font.familyName == "Menlo")
        #expect(font.pointSize == 14)
        let monaco = try #require(TerminalFont.installedFont(family: "Monaco", size: 12))
        #expect(monaco.familyName == "Monaco")
    }

    @Test func anUnknownFamilyFallsBackToSFMono() {
        let font = TerminalFont(family: "No Such Font 123", size: 16).resolve()
        let system = NSFont.monospacedSystemFont(ofSize: 16, weight: .regular)
        #expect(font == system)
        #expect(font.pointSize == 16)
        #expect(TerminalFont(family: "Monaco", size: 12).resolve(lookup: { _, _ in nil }) == NSFont.monospacedSystemFont(ofSize: 12, weight: .regular))
    }

    @Test func familiesAreUniqueSortedAndVisible() {
        let families = TerminalFont.families(fromFontNames: ["Monaco", "Menlo-Regular", "Menlo-Bold", "NoSuchFont-X"])
        #expect(families == ["Menlo", "Monaco"])
        #expect(TerminalFont.families(fromFontNames: nil).isEmpty)
        let installed = TerminalFont.installedFamilies()
        #expect(installed.contains("Menlo"))
        #expect(!installed.contains { $0.hasPrefix(".") })
    }
}

@MainActor
struct AppSettingsTests {
    let scratch = ScratchDefaults()

    func make(updater: (any Updater)? = nil, applied: @escaping @MainActor (AppearanceChoice) -> Void = { _ in }) -> AppSettings {
        AppSettings(
            preferences: AppPreferences(defaults: scratch.defaults),
            updater: updater,
            applyAppearance: applied,
            fontFamilies: { ["Menlo", "Monaco"] }
        )
    }

    @Test func theAppearanceIsAppliedAtOnceAndOnEveryChange() {
        AppPreferences(defaults: scratch.defaults).appearance = .dark
        var applied: [AppearanceChoice] = []
        let settings = make(applied: { applied.append($0) })
        #expect(applied == [.dark])
        settings.appearance = .light
        #expect(applied == [.dark, .light])
        #expect(AppPreferences(defaults: scratch.defaults).appearance == .light)
    }

    @Test func notificationsAndFontArePersisted() {
        let settings = make()
        settings.showsNotifications = false
        settings.setFontFamily("Menlo")
        settings.fontSize = 30
        let stored = AppPreferences(defaults: scratch.defaults)
        #expect(!stored.showsNotifications)
        #expect(stored.terminalFont == TerminalFont(family: "Menlo", size: 24))
        #expect(settings.fontSize == 24)
    }

    @Test func aMissingFamilyIsStillOffered() {
        var listed = 0
        let settings = AppSettings(
            preferences: AppPreferences(defaults: scratch.defaults),
            updater: nil,
            applyAppearance: { _ in },
            fontFamilies: { listed += 1; return ["Menlo"] }
        )
        #expect(!settings.isFontFamilyInstalled)
        #expect(settings.offeredFontFamilies == ["Monaco", "Menlo"])
        settings.setFontFamily("Menlo")
        #expect(settings.isFontFamilyInstalled)
        #expect(settings.offeredFontFamilies == ["Menlo"])
        #expect(listed == 1) // listed once, then cached
    }

    @Test func updatesFollowTheUpdater() {
        let fake = FakeUpdater()
        fake.automaticallyChecksForUpdates = false
        let settings = make(updater: fake)
        #expect(settings.updatesAvailable)
        #expect(!settings.checksForUpdatesAutomatically)
        settings.checksForUpdatesAutomatically = true
        #expect(fake.automaticallyChecksForUpdates)
        #expect(settings.canCheckForUpdates)
        settings.checkForUpdates()
        #expect(fake.checks == 1)
    }

    @Test func withoutAnUpdaterUpdatesAreOff() {
        let settings = make()
        #expect(!settings.updatesAvailable)
        #expect(!settings.checksForUpdatesAutomatically)
        #expect(!settings.canCheckForUpdates)
        settings.checksForUpdatesAutomatically = true
        settings.checkForUpdates()
    }
}

@MainActor
struct HostSettingsDraftTests {
    static let valid = HostSettingsDraft(ntfyEnabled: true, ntfyServer: "https://ntfy.sh", ntfyTopic: "mc-abc", projectRoots: ["~/code", "/srv/work"])

    @Test func aValidDraftHasNoProblem() {
        #expect(Self.valid.problem == nil)
        var local = Self.valid
        local.ntfyServer = " http://localhost:8080 "
        #expect(local.problem == nil)
    }

    @Test(arguments: ["", "ntfy.sh", "http://ntfy.sh", "https://u:p@ntfy.sh", "https://ntfy.sh/path", "https://ntfy.sh?x=1", "not a url", "file:///tmp"])
    func badServersAreRefused(server: String) {
        var draft = Self.valid
        draft.ntfyServer = server
        #expect(draft.problem?.hasPrefix("The ntfy server") == true)
    }

    @Test(arguments: ["", "has space", "a/b", "ü", String(repeating: "a", count: 65)])
    func badTopicsAreRefused(topic: String) {
        var draft = Self.valid
        draft.ntfyTopic = topic
        #expect(draft.problem?.hasPrefix("The topic") == true)
    }

    @Test(arguments: ["relative/path", "~user", "/tmp/a\nb", "/" + String(repeating: "a", count: 1_024)])
    func badRootsAreRefused(root: String) {
        var draft = Self.valid
        draft.projectRoots.append(root)
        #expect(draft.problem?.hasSuffix("isn’t a usable folder path.") == true)
    }

    @Test func tooManyRootsAreRefused() {
        var draft = Self.valid
        draft.projectRoots = (0...32).map { "/r/\($0)" }
        #expect(draft.problem == "Keep it to 32 project folders or fewer.")
        draft.projectRoots = ["~"]
        #expect(draft.problem == nil)
    }

    @Test func foldersInsideHomeAreStoredWithATilde() {
        let home = "/Users/me"
        #expect(HostSettingsDraft.storedPath(URL(fileURLWithPath: "/Users/me/code"), home: home) == "~/code")
        #expect(HostSettingsDraft.storedPath(URL(fileURLWithPath: "/Users/me"), home: home) == "~")
        #expect(HostSettingsDraft.storedPath(URL(fileURLWithPath: "/Users/meta/x"), home: home) == "/Users/meta/x")
        #expect(HostSettingsDraft.storedPath(URL(fileURLWithPath: "/Volumes/Work/../Work/src"), home: home) == "/Volumes/Work/src")
    }
}

/// A host config on disk and the settings that edit it.
@MainActor
final class HostSettingsRig {
    let root: HostRoot
    var reloads = 0
    var reloadResult = true
    private(set) var settings: HostSettings!

    init() throws {
        root = try HostRoot()
        settings = HostSettings(url: root.paths.config, home: "/Users/me") { [unowned self] in
            reloads += 1
            return reloadResult
        }
    }

    deinit {
        root.cleanUp()
    }

    var stored: HostConfig { get throws { try HostConfig.load(from: root.paths.config) } }
}

@MainActor
@Suite(.serialized)
struct HostSettingsTests {
    @Test func loadsTheConfigFile() throws {
        let rig = try HostSettingsRig()
        let settings = rig.settings!
        #expect(settings.draft == nil)
        #expect(!settings.hasChanges)
        settings.load()
        let draft = try #require(settings.draft)
        #expect(draft.ntfyTopic == "mc-unused-topic")
        #expect(draft.ntfyServer == "https://ntfy.sh")
        #expect(!draft.ntfyEnabled)
        #expect(settings.loadProblem == nil)
        #expect(!settings.hasChanges)
        #expect(!settings.canSave)
    }

    @Test func aMissingFileIsExplained() throws {
        let rig = try HostSettingsRig()
        try FileManager.default.removeItem(at: rig.root.paths.config)
        rig.settings.load()
        #expect(rig.settings.draft == nil)
        #expect(rig.settings.loadProblem == "The host’s settings appear here once it has started.")
    }

    @Test func editsSurviveAReload() throws {
        let rig = try HostSettingsRig()
        rig.settings.load()
        rig.settings.draft?.ntfyEnabled = true
        rig.settings.load()
        #expect(rig.settings.draft?.ntfyEnabled == true)
        #expect(rig.settings.hasChanges)
    }

    @Test func savingWritesValidatedSettingsAndAppliesThem() async throws {
        let rig = try HostSettingsRig()
        let settings = rig.settings!
        settings.load()
        settings.draft?.ntfyEnabled = true
        settings.draft?.ntfyServer = " https://push.example.com "
        settings.generateTopic()
        settings.addFolder(.success(URL(fileURLWithPath: "/Users/me/src", isDirectory: true)))
        #expect(settings.canSave)
        await settings.save()
        #expect(settings.status == .applied)
        #expect(rig.reloads == 1)
        let stored = try rig.stored
        #expect(stored.ntfy.enabled)
        #expect(stored.ntfy.server.absoluteString == "https://push.example.com")
        #expect(stored.ntfy.topic.hasPrefix("mc-") && stored.ntfy.topic != "mc-unused-topic")
        #expect(stored.projectRoots.last == "~/src")
        #expect(stored.claudePath == "/usr/bin/true")
        #expect(rig.root.mode(rig.root.paths.config) == 0o600)
        #expect(!settings.hasChanges)
    }

    @Test func withoutARunningHostItAppliesOnTheNextStart() async throws {
        let rig = try HostSettingsRig()
        rig.reloadResult = false
        rig.settings.load()
        rig.settings.draft?.ntfyEnabled = true
        await rig.settings.save()
        #expect(rig.settings.status == .savedForNextStart)
    }

    @Test func nothingIsWrittenWhileThereIsAProblem() async throws {
        let rig = try HostSettingsRig()
        await rig.settings.save() // not loaded
        rig.settings.load()
        rig.settings.draft?.ntfyTopic = "bad topic"
        #expect(rig.settings.hasChanges)
        #expect(!rig.settings.canSave)
        await rig.settings.save()
        #expect(rig.reloads == 0)
        #expect(try rig.stored.ntfy.topic == "mc-unused-topic")
        #expect(rig.settings.status == nil)
    }

    @Test func aFailedWriteIsReported() async throws {
        let rig = try HostSettingsRig()
        rig.settings.load()
        rig.settings.draft?.ntfyEnabled = true
        // The folder disappears, so the atomic write cannot create its temporary file.
        try FileManager.default.removeItem(at: rig.root.paths.root)
        await rig.settings.save()
        #expect(rig.settings.status == .failed("Couldn’t write the settings file."))
        #expect(rig.reloads == 0)
    }

    @Test func foldersAreAddedOnceAndRemoved() throws {
        let rig = try HostSettingsRig()
        let settings = rig.settings!
        settings.load()
        let before = settings.draft?.projectRoots ?? []
        settings.addFolder(.success(URL(fileURLWithPath: "/Users/me/code")))
        settings.addFolder(.success(URL(fileURLWithPath: "/Users/me/code")))
        settings.addFolder(.success(URL(string: "https://example.com/x")!))
        settings.addFolder(.failure(CocoaError(.userCancelled)))
        #expect(settings.draft?.projectRoots == before + ["~/code"])
        settings.removeRoot("~/code")
        #expect(settings.draft?.projectRoots == before)
    }
}

@MainActor
@Suite(.serialized)
struct HostReloadTests {
    func listProjects(_ path: String) async throws -> [String] {
        let channel = try LocalSocketChannel(path: path)
        var lines = channel.lines().makeAsyncIterator()
        try await channel.write(LineCodec.encode(ClientMessage.hello(cursor: nil)))
        try await channel.write(LineCodec.encode(ClientMessage.listProjects))
        var names: [String]?
        while names == nil, let line = try await lines.next() {
            switch try LineCodec.decode(ServerMessage.self, from: line) {
            case .projects(let projects): names = projects.map(\.name)
            case .error: names = [] // a root that does not exist yet
            default: break
            }
        }
        await channel.close()
        return names ?? []
    }

    /// What the supervisor answers to opening `project`, over the control socket.
    func openProject(_ project: String, on path: String) async throws -> ServerMessage? {
        let channel = try LocalSocketChannel(path: path)
        var lines = channel.lines().makeAsyncIterator()
        try await channel.write(LineCodec.encode(ClientMessage.openProject(projectPath: project)))
        let reply = try await lines.next().map { try LineCodec.decode(ServerMessage.self, from: $0) }
        await channel.close()
        return reply
    }

    @Test func theRunningHostHasASupervisorThatOpensOnlyItsProjects() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let projects = root.base.appendingPathComponent("code")
        let atelier = projects.appendingPathComponent("atelier")
        try FileManager.default.createDirectory(at: atelier.appendingPathComponent(".git"), withIntermediateDirectories: true)
        var config = try HostConfig.load(from: root.paths.config)
        config.projectRoots = [projects.path]
        try config.save(to: root.paths.config)
        let runtime = makeRuntime(root)
        try await runtime.start()
        defer { runtime.stop() }

        guard case .projectState(let state)? = try await openProject(atelier.path, on: runtime.controlSocketPath) else {
            Issue.record("the supervisor did not answer with the project's state")
            return
        }
        #expect(state.projectPath == atelier.path)
        #expect(state.ideas.isEmpty)
        #expect(try await openProject("/etc", on: runtime.controlSocketPath) == .error("unknown project"))
    }

    @Test func theRunningHostAppliesEditedProjectRootsAndNtfy() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let runtime = makeRuntime(root)
        #expect(await !runtime.reloadConfig()) // not running yet
        try await runtime.start()
        #expect(try await listProjects(runtime.controlSocketPath).isEmpty)

        let projects = root.base.appendingPathComponent("more")
        try FileManager.default.createDirectory(at: projects.appendingPathComponent("atelier/.git"), withIntermediateDirectories: true)
        var config = try HostConfig.load(from: root.paths.config)
        config.projectRoots = [projects.path]
        config.ntfy.enabled = true
        try config.save(to: root.paths.config)
        #expect(await runtime.reloadConfig())
        #expect(try await listProjects(runtime.controlSocketPath) == ["atelier"])

        try Data("{".utf8).write(to: root.paths.config)
        #expect(await !runtime.reloadConfig())
        runtime.stop()
    }

    @Test func aCoordinatorWithoutAHostHasNothingToReload() async {
        let model = AppModel()
        let coordinator = AppCoordinator(
            role: .client, model: model,
            makeConnection: { _ in HostConnection(makeChannel: { ScriptedChannel() }) },
            host: nil,
            notifications: NotificationRouter(center: nil, model: model, isAppActive: { false }, onOpen: {})
        )
        #expect(await !coordinator.reloadHostConfig())
    }
}

@MainActor
@Suite(.serialized)
struct SettingsShellTests {
    @Test func theStoredAppearanceIsAppliedAtLaunch() throws {
        let rig = try ShellRig()
        rig.store.preferences.appearance = .light
        var applied: [AppearanceChoice] = []
        var environment = rig.environment()
        environment.applyAppearance = { applied.append($0) }
        let shell = AppShell(environment: environment)
        #expect(applied == [.light])
        shell.settings.appearance = .dark
        #expect(applied == [.light, .dark])
    }

    @Test func theStudioHasHostSettingsThatApplyLive() async throws {
        let rig = try ShellRig()
        rig.store.save(role: .both, clientConfig: nil)
        let shell = AppShell(environment: rig.environment())
        #expect(shell.role == .both)
        let host = try #require(shell.hostSettings)
        #expect(host.url == rig.root.paths.config)
        #expect(await eventually { shell.model.connection == .connected })
        host.load()
        host.draft?.ntfyEnabled = true
        await host.save()
        #expect(host.status == .applied)
        shell.changeRole()
        #expect(shell.hostSettings == nil)
        #expect(shell.role == nil)
        await shell.shutdown()
    }

    @Test func aLaptopHasNoHostSettings() throws {
        let rig = try ShellRig()
        let config = try #require(ClientConfig(host: "me@studio.local", socketPath: "/Users/me/control.sock"))
        rig.store.save(role: .client, clientConfig: config)
        let shell = AppShell(environment: rig.environment())
        #expect(shell.role == .client)
        #expect(shell.hostSettings == nil)
    }

    @Test func notificationsFollowTheSetting() async throws {
        let rig = try ShellRig()
        rig.store.save(role: .both, clientConfig: nil)
        let shell = AppShell(environment: rig.environment())
        let router = try #require(shell.notifications)
        #expect(router.shouldPost)
        shell.settings.showsNotifications = false
        #expect(!router.shouldPost)
        #expect(!rig.store.preferences.showsNotifications)
        await shell.shutdown()
    }
}

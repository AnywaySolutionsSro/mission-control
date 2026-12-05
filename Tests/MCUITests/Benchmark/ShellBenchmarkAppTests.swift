import AppKit
import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// LOOP1: the running app as the benchmark sees it, and the app starting a benchmark only
/// when launched with one.
@MainActor
@Suite(.serialized)
struct ShellBenchmarkAppTests {
    static func session(_ id: String, cost: Double?, drive: SessionDrive? = .structured, at seconds: TimeInterval = 0) -> SessionInfo {
        SessionInfo(
            id: id, name: id, projectPath: "/nonexistent/p", status: .idle, lastActivity: Date(timeIntervalSince1970: seconds),
            task: nil, costUSD: cost, drive: drive)
    }

    static func launch(_ options: Result<BenchmarkOptions, BenchmarkOptionsError>, folder: URL, quits: @escaping @MainActor () -> Void) -> BenchmarkLaunch {
        var launch = BenchmarkLaunch(
            options: options, directory: folder, windows: { [] }, screens: { NSScreen.screens }, pointer: { NSPoint(x: 4, y: 5) },
            quit: quits)
        launch.timing.ready = 0.2
        launch.timing.poll = 0.02
        return launch
    }

    @Test func withoutTheFlagNoBenchmarkStarts() throws {
        let rig = try ShellRig()
        let shell = AppShell(environment: rig.environment())
        #expect(shell.benchmarkRun == nil)
    }

    /// Launched with the flag before a role is chosen: the run waits, gives up, writes why,
    /// and quits the app.
    @Test(.timeLimit(.minutes(15))) func aLaunchWithTheFlagRunsAndQuits() async throws {
        let rig = try ShellRig()
        let folder = rig.root.base.appendingPathComponent("octopod-loop")
        var quits = 0
        var environment = rig.environment()
        environment.benchmark = Self.launch(.success(BenchmarkOptions(tag: "shell")), folder: folder) { quits += 1 }
        let shell = AppShell(environment: environment)
        let result = try #require(await shell.benchmarkRun?.value)
        #expect(result.error == "gave up waiting for a role")
        #expect(quits == 1)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("result-shell.json").path))
        let failed = AppShell(environment: { () -> AppEnvironment in
            var bad = rig.environment()
            bad.benchmark = Self.launch(.failure(.invalid("--benchmark-tag")), folder: folder) {}
            return bad
        }())
        #expect(await failed.benchmarkRun?.value.error == "--benchmark-tag has a missing or invalid value")
    }

    @Test(.timeLimit(.minutes(15))) func theAppSaysWhatItWaitsForAndOpensConversations() async throws {
        let rig = try ShellRig()
        var quits = 0
        let launch = Self.launch(.success(BenchmarkOptions()), folder: rig.root.base) { quits += 1 }
        let shell = AppShell(environment: rig.environment())
        let app = ShellBenchmarkApp(launch: launch, shell: shell)
        #expect(app.waitingFor == "a role")
        shell.setup.role = .both
        shell.choose()
        #expect(await eventually { app.waitingFor != "the connection" && app.waitingFor != "a role" })
        shell.model.sessions = []
        #expect(app.waitingFor == "sessions")
        shell.model.sessions = [
            Self.session("cheap", cost: 1, at: 1), Self.session("terminal", cost: 9, drive: .terminal, at: 9),
            Self.session("dear", cost: 5, at: 2), Self.session("new", cost: nil, at: 10), Self.session("newer", cost: nil, at: 11),
            Self.session("old", cost: 0.5, at: 0), Self.session("older", cost: nil, at: -1),
        ]
        #expect(app.waitingFor == nil)
        #expect(app.sessionCandidates == ["newer", "new", "dear", "cheap", "old"], "the newest three, then the dearest three")
        app.open(session: "dear")
        #expect(shell.model.selection.area == .sessions && shell.model.selection.sessionId == "dear")
        #expect(app.loadedRows(of: "nobody") == nil)
        let store = shell.model.timeline(for: "dear")
        store.state = .loading
        #expect(app.loadedRows(of: "dear") == nil)
        store.state = .ready
        #expect(app.loadedRows(of: "dear") == 0)
        #expect(app.link == "local" && app.versionLabel == shell.versionLabel)
        #expect(app.pointer == NSPoint(x: 4, y: 5))
        #expect(app.mainWindow() == nil)
        #expect(app.screens.count == NSScreen.screens.count)
        app.quit()
        #expect(quits == 1)
        // The app's scroll events go to AppKit's own handling (a windowless view: nothing moves).
        let view = NSScrollView(frame: CGRect(x: 0, y: 0, width: 50, height: 50))
        launch.deliver(view, try #require(ScrollDriver.event(pixels: 3, at: .zero)))
        #expect(view.contentView.bounds.origin == .zero)
        shell.lock.activate()
        #expect(app.waitingFor == "the app to be unlocked", "never measured behind the lock")
        await shell.shutdown()
    }

    /// The panels move without the sidebar's choice being saved, and the diagnostics' probe
    /// is on for the run only: the setting is never written, and off is the setting again.
    @Test func panelsAndDiagnosticsChangeNoSetting() throws {
        let rig = try ShellRig()
        let shell = AppShell(environment: rig.environment())
        let app = ShellBenchmarkApp(launch: Self.launch(.success(BenchmarkOptions()), folder: rig.root.base) {}, shell: shell)
        let pinned = shell.sidebar.isPinned
        app.toggleSidebarPin()
        #expect(shell.sidebar.isPinned != pinned)
        #expect(SidebarPreferences(defaults: rig.scratch.defaults).keepsSidebarOpen == false)
        #expect(rig.scratch.defaults.object(forKey: SidebarPreferences.keepOpenKey) == nil, "nothing saved")
        app.toggleSidebarPin()
        #expect(shell.sidebar.isPinned == pinned)
        app.toggleSessionList()
        #expect(!shell.model.isSessionListShown)
        app.toggleSessionList()
        var seconds = 0
        app.runDiagnostics(true) { _ in seconds += 1 }
        #expect(shell.diagnostics.isOn && shell.diagnostics.onSecond != nil)
        #expect(!shell.settings.performanceDiagnostics)
        #expect(rig.scratch.defaults.object(forKey: AppPreferences.performanceDiagnosticsKey) == nil)
        app.runDiagnostics(false, onSecond: nil)
        #expect(!shell.diagnostics.isOn && shell.diagnostics.onSecond == nil)
        shell.settings.performanceDiagnostics = true
        app.runDiagnostics(false, onSecond: nil)
        #expect(shell.diagnostics.isOn, "back to the setting, which is on")
        #expect(shell.diagnostics.writesLog, "the owner's setting writes the log")
        app.runDiagnostics(true) { _ in }
        #expect(shell.diagnostics.isOn && !shell.diagnostics.writesLog, "a run's probe never writes the log, even with the setting on")
        app.runDiagnostics(false, onSecond: nil)
        #expect(shell.diagnostics.writesLog)
    }
}

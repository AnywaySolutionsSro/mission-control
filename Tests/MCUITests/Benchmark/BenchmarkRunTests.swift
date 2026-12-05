import AppKit
import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// LOOP1: a benchmark run against a pretend app: what it waits for, which conversation it
/// picks, what it measures, and that it always writes its result and quits.
@MainActor
@Suite(.testWindows, .serialized)
struct BenchmarkRunTests {
    final class FakeApp: BenchmarkApp {
        var waitingFor: String?
        var sessionCandidates: [String] = ["a", "b", "c"]
        var rows: [String: Int] = ["a": 120, "b": 400]
        var opened: [String] = []
        var listToggles = 0
        var pinToggles = 0
        var diagnostics: [Bool] = []
        var onSecond: (@MainActor (RenderProbe) -> Void)?
        var window: NSWindow?
        var screens: [BenchmarkScreen] = []
        var pointer = NSPoint.zero
        var quits = 0
        let link = "remote"
        let versionLabel = "Octopod 1.00.00"

        func open(session id: String) { opened.append(id) }
        func loadedRows(of id: String) -> Int? { rows[id] }
        /// The app locks while the session list toggles (the owner's lock timer, mid-run).
        var locksDuringList = false
        func toggleSessionList() {
            listToggles += 1
            if locksDuringList { waitingFor = "the app to be unlocked" }
        }
        func toggleSidebarPin() { pinToggles += 1 }

        func runDiagnostics(_ on: Bool, onSecond: (@MainActor (RenderProbe) -> Void)?) {
            diagnostics.append(on)
            self.onSecond = onSecond
        }

        func mainWindow() -> NSWindow? { window }
        func quit() { quits += 1 }
    }

    /// A clock the run's sleeps move, so a run of "seconds" takes no time; each sleep also
    /// ends a diagnostics second.
    @MainActor
    final class Time {
        var now = 0.0
        var cpu = 0.0
        weak var app: FakeApp?
        let probe = RenderProbe()

        func sleep(_ seconds: Double) async {
            now += seconds
            cpu += seconds / 10
            probe.noteRootLayout(took: .milliseconds(1))
            app?.onSecond?(probe)
            probe.reset()
            await Task.yield()
        }
    }

    static func fast() -> BenchmarkRun.Timing {
        var timing = BenchmarkRun.Timing()
        timing.tick = 0.05
        timing.ready = 3
        timing.rows = 1
        return timing
    }

    static func run(
        _ app: FakeApp, options: Result<BenchmarkOptions, BenchmarkOptionsError> = .success(BenchmarkOptions(seconds: 5)),
        folder: URL
    ) async -> BenchmarkResult {
        let time = Time()
        time.app = app
        let output = BenchmarkOutput(directory: folder, tag: "t", date: Date(timeIntervalSince1970: 0)) { _ in }
        let run = BenchmarkRun(
            options: options, app: app, output: output, timing: fast(), now: { time.now }, cpu: { time.cpu },
            sleep: { await time.sleep($0) }, deliver: BenchmarkWindowTests.scrollByHand)
        return await run.run()
    }

    static func folder() -> URL {
        let folder = BenchmarkOutputTests.folder()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The whole run on a window with a long conversation: the longest of the first
    /// candidates is chosen, the conversation really scrolls, the panels toggle an even
    /// number of times, every phase is measured, and the result is written before quitting.
    @Test(.timeLimit(.minutes(15))) func aRunMeasuresEveryPhaseAndQuits() async throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (window, big) = BenchmarkWindowTests.window()
        let app = FakeApp()
        app.window = window
        app.screens = [BenchmarkWindowTests.laptop]
        let result = await Self.run(app, folder: folder)
        #expect(result.error == nil)
        #expect(app.opened == ["a", "b", "c", "b"], "the longest loaded conversation")
        #expect(result.scroll.sessionId == "b" && result.scroll.rows == 400)
        #expect(result.scroll.candidates == [
            BenchmarkCandidate(sessionId: "a", rows: 120), BenchmarkCandidate(sessionId: "b", rows: 400),
            BenchmarkCandidate(sessionId: "c", rows: nil),
        ])
        #expect(result.scroll.events > 50 && result.scroll.distancePt > 1_000)
        #expect(result.scroll.documentHeightPt == 20_000)
        #expect(app.listToggles == 6 && app.pinToggles == 6)
        #expect(app.diagnostics == [true, false] && app.quits == 1)
        #expect(result.phases.map(\.phase) == [.idle, .scroll, .sessionList, .sidebar, .resize])
        #expect(result.summary?.phase == .scroll)
        #expect(result.perSecond.contains { $0.phase == .scroll && $0.probe.layouts == 1 })
        #expect(Set(result.longFramesByPhase.keys) == ["idle", "scroll", "sessionList", "sidebar", "resize"])
        #expect(result.environment.screenName == "Built-in Retina Display" && result.environment.builtInScreen)
        #expect(result.environment.refreshHz == 120 && result.environment.link == "remote")
        #expect(result.environment.appVersion == "Octopod 1.00.00" && !result.environment.system.isEmpty)
        #expect(!result.environment.pointerOverConversation)
        #expect(result.requestedSeconds == 5 && result.requestedScreen == "current" && result.scenario == "scroll")
        #expect(result.startedAt == "1970-01-01T00:00:00Z")
        #expect(window.contentRect(forFrameRect: window.frame).size == CGSize(width: 900, height: 600), "the window is put back")
        #expect(big.window === window)
        let written = try JSONDecoder().decode(BenchmarkResult.self, from: Data(contentsOf: folder.appendingPathComponent("result-t.json")))
        #expect(written == result)
        #expect(try String(contentsOf: folder.appendingPathComponent("status-t.txt"), encoding: .utf8) == "done\n")
    }

    @Test(.timeLimit(.minutes(15))) func aGivenSessionIsScrolledWithoutLookingAtOthers() async throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (window, _) = BenchmarkWindowTests.window()
        let app = FakeApp()
        app.window = window
        app.screens = [BenchmarkWindowTests.laptop]
        let result = await Self.run(app, options: .success(BenchmarkOptions(sessionId: "a", seconds: 5)), folder: folder)
        #expect(result.error == nil && app.opened == ["a"] && result.scroll.rows == 120)
    }

    /// Each way a run can stop early still writes a result that says why, and quits.
    @Test(.timeLimit(.minutes(15)), arguments: [
        "options", "waiting", "unknown session", "nothing loads", "no rows", "no window", "no screen", "no conversation",
    ])
    func aRunThatCannotMeasureSaysWhyAndQuits(stop: String) async throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (window, _) = BenchmarkWindowTests.window()
        let app = FakeApp()
        app.window = window
        app.screens = [BenchmarkWindowTests.laptop]
        var options: Result<BenchmarkOptions, BenchmarkOptionsError> = .success(BenchmarkOptions(seconds: 5))
        let expected: String
        switch stop {
        case "options":
            options = .failure(.unknown("--benchmark-x"))
            expected = "--benchmark-x is not a benchmark option"
        case "waiting":
            app.waitingFor = "the app to be unlocked"
            expected = "gave up waiting for the app to be unlocked"
        case "unknown session":
            options = .success(BenchmarkOptions(sessionId: "zz", seconds: 5))
            expected = "no conversation zz"
        case "nothing loads":
            app.rows = [:]
            expected = "no conversation loaded"
        case "no rows":
            options = .success(BenchmarkOptions(sessionId: "c", seconds: 5))
            expected = "the conversation did not load"
        case "no window":
            app.window = nil
            expected = "no window"
        case "no screen":
            options = .success(BenchmarkOptions(seconds: 5, screen: .external))
            expected = "no external screen"
        default:
            window.contentView = NSView()
            expected = "no conversation to scroll"
        }
        let result = await Self.run(app, options: options, folder: folder)
        #expect(result.error == expected)
        #expect(app.quits == 1)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("result-t.json").path))
    }

    /// The app locking between phases ends the run with an error: nothing measured behind the
    /// lock counts, later phases never start, and the result is still written and the app quit.
    @Test(.timeLimit(.minutes(15))) func anAppThatLocksMidRunStopsTheRun() async throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (window, _) = BenchmarkWindowTests.window()
        let app = FakeApp()
        app.window = window
        app.screens = [BenchmarkWindowTests.laptop]
        app.locksDuringList = true
        let result = await Self.run(app, folder: folder)
        #expect(result.error == "stopped: the app is waiting for the app to be unlocked")
        #expect(app.pinToggles == 0, "the sidebar phase never started")
        #expect(app.quits == 1 && app.diagnostics == [true, false])
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("result-t.json").path))
    }
}

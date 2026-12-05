import AppKit
import Foundation

/// The laptop benchmark (`--octopod-benchmark scroll`, LOOP1): waits for the Studio, opens
/// the longest conversation, scrolls it like a trackpad, hides and shows the sessions list,
/// pins and unpins the sidebar, resizes the window, writes what it measured to
/// `result-<tag>.json` and quits. It only reads and looks (`BenchmarkApp`).
@MainActor
public final class BenchmarkRun {
    /// How long each step takes or may take.
    struct Timing {
        var ready: Double = 120
        var rows: Double = 10
        var settle: Double = 1.5
        var idle: Double = 2
        var toggles = 6
        var toggleGap: Double = 0.8
        var resizeSteps: [CGFloat] = [-120, -120, -120, 120, 120, 120]
        var resizeGap: Double = 0.5
        /// Conversations looked at when choosing the longest.
        var candidates = 6
        var poll: Double = 0.25
        /// The scroll events' pace.
        var tick: Double = 1.0 / 120
    }

    private let options: Result<BenchmarkOptions, BenchmarkOptionsError>
    private let app: any BenchmarkApp
    private let output: BenchmarkOutput
    private let timing: Timing
    private let now: () -> Double
    private let sleep: (Double) async -> Void
    private let recorder: BenchmarkRecorder
    private var result = BenchmarkResult()
    private var frameClock: BenchmarkFrameClock?
    private var busyMeter: MainThreadBusyMeter?
    private let deliver: @MainActor (NSScrollView, NSEvent) -> Void

    init(
        options: Result<BenchmarkOptions, BenchmarkOptionsError>, app: any BenchmarkApp, output: BenchmarkOutput,
        timing: Timing = Timing(), now: @escaping () -> Double = MonotonicClock.seconds,
        cpu: @escaping () -> Double = ProcessCPU.seconds,
        sleep: @escaping (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
        deliver: @escaping @MainActor (NSScrollView, NSEvent) -> Void
    ) {
        self.deliver = deliver
        self.options = options
        self.app = app
        self.output = output
        self.timing = timing
        self.now = now
        self.sleep = sleep
        recorder = BenchmarkRecorder(now: now, cpu: cpu)
    }

    /// Runs, writes the result (also when it stops early) and quits the app.
    @discardableResult
    public func run() async -> BenchmarkResult {
        result.startedAt = output.timestamp
        switch options {
        case .failure(let error):
            result.error = error.message
        case .success(let options):
            result.requestedSeconds = options.seconds
            result.requestedScreen = options.screen.rawValue
            result.scenario = options.scenario.rawValue
            do {
                try await measure(options)
            } catch {
                result.error = error.message
            }
        }
        stopMeters()
        app.runDiagnostics(false, onSecond: nil)
        output.status("done")
        output.write(result)
        app.quit()
        return result
    }

    private func measure(_ options: BenchmarkOptions) async throws(BenchmarkStop) {
        output.status(BenchmarkPhase.setup.rawValue)
        try await waitUntilReady()
        let session = try await chooseSession(options.sessionId)
        app.open(session: session)
        result.scroll.sessionId = session
        result.scroll.rows = try await waitForRows(of: session)
        guard let found = app.mainWindow() else { throw BenchmarkStop("no window") }
        let window = BenchmarkWindow(window: found)
        defer { window.restore() }
        guard let screen = window.move(to: options.screen, screens: app.screens) else {
            throw BenchmarkStop("no \(options.screen.rawValue) screen")
        }
        await sleep(timing.settle)
        guard let scroller = window.conversation() else { throw BenchmarkStop("no conversation to scroll") }
        let pointerOver = window.bringUnder(pointer: app.pointer, scrollView: scroller, screen: screen)
        result.environment = environment(window.window, screen: screen, pointerOver: pointerOver)
        startMeters(on: found)
        try await phases(options, window: window, scroller: scroller)
    }

    private func phases(_ options: BenchmarkOptions, window: BenchmarkWindow, scroller: NSScrollView) async throws(BenchmarkStop) {
        enter(.idle)
        await sleep(timing.idle)
        try checkUnlocked()
        enter(.scroll)
        let driver = ScrollDriver(scrollView: scroller, deliver: deliver)
        await scroll(driver, for: Double(options.seconds))
        driver.look()
        result.scroll.events = driver.events
        result.scroll.distancePt = FrameStats.rounded(driver.distance)
        result.scroll.documentHeightPt = FrameStats.rounded(Double(scroller.contentView.documentRect.height))
        try checkUnlocked()
        enter(.sessionList)
        await toggle(app.toggleSessionList)
        try checkUnlocked()
        enter(.sidebar)
        await toggle(app.toggleSidebarPin)
        try checkUnlocked()
        enter(.resize)
        for step in timing.resizeSteps {
            window.resize(widthBy: step)
            await sleep(timing.resizeGap)
        }
        finish()
    }

    private func finish() {
        let phases = recorder.summaries()
        result.phases = phases
        result.perSecond = recorder.seconds
        result.summary = phases.first { $0.phase == .scroll }
        result.longFramesByPhase = Dictionary(uniqueKeysWithValues: phases.map { ($0.phase.rawValue, $0.frames.overBudget) })
        result.environment.budgetMs = FrameStats.ms(recorder.budget)
    }

    private func enter(_ phase: BenchmarkPhase) {
        recorder.enter(phase)
        output.status(phase.rawValue)
    }

    private func scroll(_ driver: ScrollDriver, for seconds: Double) async {
        var gesture = ScrollGesture()
        let end = now() + seconds
        var last = now()
        while now() < end {
            await sleep(timing.tick)
            let time = now()
            if let delta = gesture.next(dt: time - last) {
                driver.send(delta)
            }
            last = time
        }
    }

    /// An even number of toggles, so the panel ends as it began.
    private func toggle(_ action: () -> Void) async {
        for _ in 0..<(timing.toggles / 2 * 2) {
            action()
            await sleep(timing.toggleGap)
        }
    }

    /// Between phases: the app locking (or losing its connection) mid-run ends it with an error;
    /// what was measured behind the lock would be meaningless, and the lock is never bypassed.
    private func checkUnlocked() throws(BenchmarkStop) {
        if let waiting = app.waitingFor { throw BenchmarkStop("stopped: the app is waiting for \(waiting)") }
    }

    private func waitUntilReady() async throws(BenchmarkStop) {
        let end = now() + timing.ready
        while let waiting = app.waitingFor {
            guard now() < end else { throw BenchmarkStop("gave up waiting for \(waiting)") }
            await sleep(timing.poll)
        }
    }

    /// The given session, or the one with the most rows among the likeliest candidates.
    private func chooseSession(_ requested: String?) async throws(BenchmarkStop) -> String {
        let candidates = app.sessionCandidates
        if let requested {
            guard candidates.contains(requested) else { throw BenchmarkStop("no conversation \(requested)") }
            return requested
        }
        var best: (id: String, rows: Int)?
        for id in candidates.prefix(timing.candidates) {
            app.open(session: id)
            let loaded = try? await waitForRows(of: id)
            result.scroll.candidates.append(BenchmarkCandidate(sessionId: id, rows: loaded))
            guard let rows = loaded else { continue }
            if rows > best?.rows ?? -1 { best = (id, rows) }
        }
        guard let best else { throw BenchmarkStop("no conversation loaded") }
        return best.id
    }

    private func waitForRows(of id: String) async throws(BenchmarkStop) -> Int {
        let end = now() + timing.rows
        repeat {
            if let rows = app.loadedRows(of: id) { return rows }
            await sleep(timing.poll)
        } while now() < end
        throw BenchmarkStop("the conversation did not load")
    }

    private func environment(_ window: NSWindow, screen: BenchmarkScreen, pointerOver: Bool) -> BenchmarkEnvironment {
        var environment = BenchmarkEnvironment()
        environment.screenName = screen.name
        environment.builtInScreen = screen.builtIn
        environment.refreshHz = screen.refreshHz
        environment.scale = Double(window.backingScaleFactor)
        environment.windowWidth = Double(window.frame.width)
        environment.windowHeight = Double(window.frame.height)
        environment.link = app.link
        environment.pointerOverConversation = pointerOver
        environment.appVersion = app.versionLabel
        environment.system = ProcessInfo.processInfo.operatingSystemVersionString
        return environment
    }

    private func startMeters(on window: NSWindow) {
        let recorder = recorder
        app.runDiagnostics(true) { recorder.endSecond(probe: ProbeCounts($0)) }
        let clock = BenchmarkFrameClock { recorder.noteFrame(at: $0, budget: $1) }
        clock.start(on: window)
        frameClock = clock
        let meter = MainThreadBusyMeter { recorder.noteBusy($0) }
        meter.start()
        busyMeter = meter
    }

    private func stopMeters() {
        frameClock?.stop()
        busyMeter?.stop()
    }
}

/// Why a run stopped before measuring everything.
struct BenchmarkStop: Error {
    let message: String

    init(_ message: String) {
        self.message = message
    }
}

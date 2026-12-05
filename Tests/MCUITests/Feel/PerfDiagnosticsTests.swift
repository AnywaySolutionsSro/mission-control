import AppKit
import Foundation
import MCProtocol
import Observation
import Synchronization
import SwiftUI
import Testing
@testable import MCUI

/// FEEL3: observed state is written only when what it shows changes, the window's root
/// answers its minimum without measuring, and the performance diagnostics count and write
/// one line a second.
@MainActor
struct ObservedWriteTests {
    /// Whether reading `read` is invalidated by `write`.
    static func invalidates(_ read: () -> Void, by write: () -> Void) -> Bool {
        let fired = Mutex(false)
        withObservationTracking(read) { fired.withLock { $0 = true } }
        write()
        return fired.withLock { $0 }
    }

    static func model() -> (AppModel, RenderProbe) {
        let model = LongConversation.model(items: 40)
        let probe = RenderProbe()
        model.probe = probe
        return (model, probe)
    }

    @Test func scrollReportsThatChangeNothingWriteNothing() {
        let (model, probe) = Self.model()
        let store = model.timeline(for: LongConversation.sessionId)
        // The user scrolls away: following stops, once.
        #expect(Self.invalidates({ _ = store.follower }, by: {
            model.conversationScrolled(distanceFromBottom: 600, byUser: true, in: LongConversation.sessionId)
        }))
        // Every further report while reading changes nothing, and writes nothing.
        for distance in stride(from: 650.0, through: 4_000, by: 50) {
            #expect(!Self.invalidates({ _ = store.follower }, by: {
                model.conversationScrolled(distanceFromBottom: distance, byUser: true, in: LongConversation.sessionId)
            }))
        }
        #expect(probe.writes[.conversationScrolled] == 1)
        // Back at the bottom: following again, one more write.
        model.conversationScrolled(distanceFromBottom: 10, byUser: false, in: LongConversation.sessionId)
        #expect(store.follower.isFollowing)
        #expect(probe.writes[.conversationScrolled] == 2)
    }

    @Test func theModelCountsItsClockRoundTripsAndTimelineApplies() {
        let (model, probe) = Self.model()
        model.tick()
        model.apply(.connected)
        model.apply(latency: .milliseconds(30))
        model.apply(latency: .milliseconds(30))
        model.apply(.timeline(sessionId: LongConversation.sessionId, items: [TimelineFixtures.user("u-new", 1, "More")], reset: false))
        #expect(probe.writes[.clock] == 1)
        #expect(probe.writes[.latency] == 1)
        #expect(probe.writes[.timelineApply] == 1)
        #expect(probe.timelineUpdates == 1)
    }

    @Test func aListingAnsweredTheSameRedrawsNoChip() {
        let model = ArtifactsModel(
            downloadRoot: URL(fileURLWithPath: "/nonexistent/d"), previewRoot: URL(fileURLWithPath: "/nonexistent/p"),
            revealer: RevealRecorder(), send: { _ in })
        let items = [MentionFixtures.report]
        model.refresh(sessionId: "s-1")
        model.apply(.artifactError(id: "x", code: .refused, message: "outside the project"))
        #expect(model.notice != nil)
        model.apply(.artifacts(sessionId: "s-1", items: items))
        #expect(model.notice == nil, "a listing clears the notice")
        #expect(!Self.invalidates({ _ = model.listings; _ = model.loading; _ = model.notice }, by: {
            model.apply(.artifacts(sessionId: "s-1", items: items))
        }))
        // A refresh while one is already asked for changes nothing either.
        model.refresh(sessionId: "s-1")
        #expect(!Self.invalidates({ _ = model.loading }, by: { model.refresh(sessionId: "s-1") }))
        #expect(Self.invalidates({ _ = model.listings }, by: {
            model.apply(.artifacts(sessionId: "s-1", items: []))
        }))
    }

    @Test func thePointerWritesOnlyWhenItComesOrGoes() {
        let pointer = SidebarPointer()
        #expect(!pointer.update(false))
        #expect(pointer.update(true))
        #expect(!Self.invalidates({ _ = pointer.isInside }, by: { pointer.set(true) }))
        #expect(pointer.isInside)
    }

    /// A hover reader's own state is written only when the pointer comes or goes.
    @Test func aHoverIsWrittenOnlyWhenItChanges() {
        var inside = false
        let state = Binding(get: { inside }, set: { inside = $0 })
        let probe = RenderProbe()
        let write = HoverWrite(isInside: state, probe: probe)
        write.apply(false)
        #expect(probe.writes.isEmpty, "already outside: nothing written")
        write.apply(true)
        write.apply(true)
        #expect(inside)
        #expect(probe.writes[.hover] == 1)
        HoverWrite(isInside: state, probe: nil).apply(false)
        #expect(!inside)
    }
}

@MainActor
@Suite(.testWindows)
struct WindowMinimumTests {
    let minimum = CGSize(width: 960, height: 620)

    @Test func aMinimumQuestionIsAnsweredWithoutMeasuring() {
        var asked = 0
        let ideal = { () -> CGSize in asked += 1; return CGSize(width: 1_300, height: 800) }
        #expect(WindowMinimum.size(for: .zero, minimum: minimum, ideal: ideal) == minimum)
        #expect(WindowMinimum.size(for: ProposedViewSize(width: 1_200, height: 700), minimum: minimum, ideal: ideal)
            == CGSize(width: 1_200, height: 700))
        #expect(WindowMinimum.size(for: ProposedViewSize.infinity, minimum: minimum, ideal: ideal) == CGSize(width: CGFloat.infinity, height: CGFloat.infinity))
        #expect(asked == 0)
        #expect(WindowMinimum.size(for: .unspecified, minimum: minimum, ideal: ideal) == CGSize(width: 1_300, height: 800))
        #expect(WindowMinimum.size(for: ProposedViewSize(width: nil, height: 10), minimum: minimum, ideal: ideal)
            == CGSize(width: 1_300, height: 620))
        #expect(asked == 2)
        #expect(WindowMinimum.asksMinimum(.zero, minimum: minimum))
        #expect(WindowMinimum.asksMinimum(ProposedViewSize(width: 2_000, height: 620), minimum: minimum))
        #expect(!WindowMinimum.asksMinimum(ProposedViewSize(width: 2_000, height: 700), minimum: minimum))
        #expect(!WindowMinimum.asksMinimum(.unspecified, minimum: minimum))
    }

    @Test(.timeLimit(.minutes(15))) func itCountsAndTimesItsPassesForTheDiagnostics() async {
        let probe = RenderProbe()
        let host = NSHostingView(rootView: Color.clear.windowMinimum(width: 300, height: 200, probe: probe))
        host.sizingOptions = [.minSize]
        let window = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        defer { window.close() }
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        #expect(await eventually {
            host.layoutSubtreeIfNeeded()
            return window.contentMinSize == CGSize(width: 300, height: 200)
        }, "\(window.contentMinSize)")
        #expect(probe.rootLayouts >= 1)
        #expect(probe.minimumSizings >= 1)
        // With no content there is nothing to measure or place.
        let emptyProbe = NSHostingView(rootView: WindowMinimum(minimum: .zero) { SizingProbe(probe: nil) { EmptyView() } }.fixedSize())
        #expect(emptyProbe.fittingSize == .zero)
        let empty = NSHostingView(rootView: WindowMinimum(minimum: .zero) { EmptyView() }.fixedSize())
        #expect(empty.fittingSize == .zero)
        // Without a probe it only lays out.
        let plain = NSHostingView(rootView: Color.clear.windowMinimum(width: 300, height: 200))
        plain.frame = CGRect(x: 0, y: 0, width: 500, height: 400)
        plain.layoutSubtreeIfNeeded()
        #expect(plain.fittingSize.width >= 300)
    }
}

@MainActor
struct PerfCounterTests {
    @Test func framesOverTheDisplaysOwnBudgetAreCounted() {
        let frames = FrameTally()
        let budget = 1.0 / 120
        frames.note(timestamp: 10, budget: budget)
        #expect(frames.count == 0, "the first frame only starts the clock")
        frames.note(timestamp: 10 + budget, budget: budget)
        frames.note(timestamp: 10 + 2 * budget, budget: budget)
        frames.note(timestamp: 10 + 5 * budget, budget: budget)
        frames.note(timestamp: 10 + 5 * budget, budget: budget)
        #expect(frames.count == 3)
        #expect(frames.overBudget == 1)
        #expect(abs(frames.longest - 3 * budget) < 1e-9)
        #expect(frames.budget == budget)
        frames.reset()
        #expect(frames.count == 0 && frames.overBudget == 0 && frames.longest == 0)
        frames.note(timestamp: 10 + 6 * budget, budget: budget)
        #expect(frames.count == 1, "measured from the frame before the reset")
    }

    @Test func messagesAreCountedByKindWithTheTimeToTheirAnswer() {
        let tally = MessageTally()
        let start = ContinuousClock.now
        tally.noteSent("listArtifacts", at: start)
        tally.noteSent("interrupt", at: start)
        tally.noteApplied("artifacts", items: 3, at: start + .milliseconds(64))
        tally.noteApplied("artifacts", items: 2, at: start + .milliseconds(70))
        tally.noteApplied("sessionUpdate", items: 0, at: start)
        #expect(tally.sent == ["listArtifacts": 1, "interrupt": 1])
        #expect(tally.received == ["artifacts": 2, "sessionUpdate": 1])
        #expect(tally.items == 5)
        #expect(tally.answerTimes == ["listArtifacts": .milliseconds(64)])
        for _ in 0..<(MessageTally.pendingCap + 4) {
            tally.noteSent("watchTimeline", at: start)
        }
        tally.reset()
        #expect(tally.sent.isEmpty && tally.received.isEmpty && tally.items == 0 && tally.answerTimes.isEmpty)
        tally.noteApplied("timeline", items: 1, at: start + .seconds(1))
        #expect(tally.answerTimes == ["watchTimeline": .seconds(1)], "a request still waiting keeps waiting")
    }

    @Test func aMessagesKindIsItsCaseName() {
        enum Plain { case bare }
        #expect(MessageTally.kind(of: .artifacts(sessionId: "s", items: [])) == "artifacts")
        #expect(MessageTally.caseName(Plain.bare) == "bare")
        #expect(MessageTally.items(in: .timeline(sessionId: "s", items: [TimelineFixtures.user("u", 0, "x")], reset: false)) == 1)
        #expect(MessageTally.items(in: .artifacts(sessionId: "s", items: [MentionFixtures.report])) == 1)
        #expect(MessageTally.items(in: .pong(nonce: 1)) == 0)
    }

    @Test func theProbeCountsAndStartsAgain() {
        let probe = RenderProbe()
        probe.note(.gitChip)
        probe.noteWrite(.hover)
        probe.noteSizing(.zero)
        probe.noteScroll()
        probe.noteTimelineUpdate()
        probe.noteRootSizing(isMinimum: true, took: .milliseconds(2))
        probe.noteRootSizing(isMinimum: false, took: .milliseconds(1))
        probe.noteRootLayout(took: .milliseconds(3))
        probe.frames.note(timestamp: 1, budget: 0.01)
        probe.frames.note(timestamp: 1.01, budget: 0.01)
        probe.messages.noteSent("ping", at: .now)
        probe.display = DisplayInfo(size: CGSize(width: 1_512, height: 945), scale: 2, framesPerSecond: 120)
        #expect(probe.count(.gitChip) == 1 && probe.writes[.hover] == 1 && probe.sizings.count == 1)
        #expect(probe.scrollEvents == 1 && probe.timelineUpdates == 1)
        #expect(probe.minimumSizings == 1 && probe.minimumSizingTime == .milliseconds(2))
        #expect(probe.rootLayouts == 1 && probe.rootLayoutTime == .milliseconds(4))
        probe.reset()
        #expect(probe.counts.isEmpty && probe.writes.isEmpty && probe.sizings.isEmpty)
        #expect(probe.scrollEvents == 0 && probe.timelineUpdates == 0 && probe.rootLayouts == 0 && probe.minimumSizings == 0)
        #expect(probe.rootLayoutTime == .zero && probe.minimumSizingTime == .zero)
        #expect(probe.frames.count == 0 && probe.messages.sent.isEmpty)
        #expect(probe.display != nil, "the display is kept")
    }
}

@MainActor
struct PerfReportTests {
    @Test func oneSecondIsOneLineInAFixedOrder() {
        let probe = RenderProbe()
        probe.display = DisplayInfo(size: CGSize(width: 1_512, height: 945), scale: 2, framesPerSecond: 120)
        probe.frames.note(timestamp: 0, budget: 1.0 / 120)
        probe.frames.note(timestamp: 0.025, budget: 1.0 / 120)
        probe.noteRootLayout(took: .microseconds(1_500))
        probe.noteRootSizing(isMinimum: true, took: .microseconds(500))
        probe.noteScroll()
        probe.noteTimelineUpdate()
        probe.noteWrite(.hover)
        probe.noteWrite(.conversationScrolled)
        probe.note(.timelineRow)
        probe.note(.conversationList)
        let start = ContinuousClock.now
        probe.messages.noteSent("listArtifacts", at: start)
        probe.messages.noteApplied("artifacts", items: 4, at: start + .milliseconds(62))
        let line = PerfReport.line(probe, context: PerfContext(page: "sessions", link: "remote", display: probe.display))
        #expect(line == """
            page=sessions link=remote window=1512x945@2x display=120Hz budget=8.3ms frames=1 overBudget=1 \
            longest=25.0ms layouts=1 layoutTime=1.5ms minSizes=1 minSizeTime=0.5ms scrolls=1 timelineApplies=1 \
            writes=conversationScrolled:1,hover:1 bodies=conversationList:1,timelineRow:1 sent=listArtifacts:1 \
            received=artifacts:1 items=4 answerTime=listArtifacts:62.0ms
            """)
        let empty = PerfReport.line(RenderProbe(), context: PerfContext(page: "home", link: "local", display: nil))
        #expect(empty == """
            page=home link=local window=- display=- budget=- frames=0 overBudget=0 longest=0.0ms layouts=0 \
            layoutTime=0.0ms minSizes=0 minSizeTime=0.0ms scrolls=0 timelineApplies=0 writes=- bodies=- sent=- \
            received=- items=0 answerTime=-
            """)
        #expect(DisplayInfo(size: .zero, scale: 1, framesPerSecond: 0).frameBudget == 1)
    }
}

@MainActor
struct PerfDiagnosticsTests {
    /// A sleep the test ends by hand, one second at a time.
    final class Seconds: Sendable {
        let stream: AsyncStream<Void>
        let tick: AsyncStream<Void>.Continuation

        init() {
            (stream, tick) = AsyncStream.makeStream()
        }

        func sleep(_ duration: Duration) async throws {
            var iterator = stream.makeAsyncIterator()
            guard await iterator.next() != nil else { throw CancellationError() }
        }
    }

    @Test(.timeLimit(.minutes(15))) func onItWritesOneLineASecondAndOffItStops() async {
        let model = AppModel()
        let seconds = Seconds()
        var lines: [String] = []
        var made = 0
        let diagnostics = PerfDiagnostics(
            model: model, makeWriter: { made += 1; return { lines.append($0) } }, link: { "remote" },
            sleep: { try await seconds.sleep($0) })
        #expect(!diagnostics.isOn && model.probe == nil)
        diagnostics.set(on: true)
        diagnostics.set(on: true)
        #expect(diagnostics.isOn && made == 1)
        let probe = model.probe
        #expect(probe != nil && probe === diagnostics.probe)
        probe?.noteScroll()
        seconds.tick.yield()
        #expect(await eventually { lines.count == 1 })
        #expect(lines.first?.hasPrefix("page=\(model.selection.area) link=remote") == true)
        #expect(lines.first?.contains("scrolls=1") == true)
        #expect(probe?.scrollEvents == 0, "each second starts again")
        seconds.tick.yield()
        #expect(await eventually { lines.count == 2 })
        diagnostics.set(on: false)
        #expect(!diagnostics.isOn && model.probe == nil)
        seconds.tick.yield()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(lines.count == 2)
    }

    /// LOOP1: with no log, the seconds still pass: the benchmark's call gets the probe with
    /// its counts before each second starts again.
    @Test(.timeLimit(.minutes(15))) func withoutALogEachSecondStillReachesTheBenchmark() async {
        let model = AppModel()
        let seconds = Seconds()
        var scrolls: [Int] = []
        let diagnostics = PerfDiagnostics(model: model, makeWriter: { nil }, link: { "remote" }, sleep: { try await seconds.sleep($0) })
        diagnostics.onSecond = { scrolls.append($0.scrollEvents) }
        diagnostics.set(on: true)
        model.probe?.noteScroll()
        seconds.tick.yield()
        #expect(await eventually { scrolls == [1] })
        #expect(model.probe?.scrollEvents == 0)
        diagnostics.set(on: false)
    }

    /// LOOP2: a probe turned on without the log never makes a writer, and still reports.
    @Test(.timeLimit(.minutes(15))) func aProbeWithoutTheLogMakesNoWriter() async {
        let model = AppModel()
        let seconds = Seconds()
        var made = 0
        var lines: [String] = []
        var counted: [Int] = []
        let diagnostics = PerfDiagnostics(
            model: model, makeWriter: { made += 1; return { lines.append($0) } }, link: { "remote" },
            sleep: { try await seconds.sleep($0) })
        diagnostics.onSecond = { counted.append($0.scrollEvents) }
        diagnostics.set(on: true, writesLog: false)
        #expect(!diagnostics.writesLog)
        model.probe?.noteScroll()
        seconds.tick.yield()
        #expect(await eventually { counted == [1] })
        #expect(made == 0 && lines.isEmpty)
        diagnostics.set(on: false)
        diagnostics.set(on: true)
        #expect(diagnostics.writesLog && made == 1)
        diagnostics.set(on: false)
    }

    @Test func aProjectPageIsNamedSo() {
        let model = AppModel()
        let diagnostics = PerfDiagnostics(model: model, makeWriter: { { _ in } }, link: { "local" })
        model.projectPage = ProjectPageStore(projectPath: "/nonexistent/atelier", name: "atelier", budget: model.supervisorBudget)
        #expect(diagnostics.context(RenderProbe()).page == "project")
    }

    @Test func theLogRotatesInItsFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mc-perf-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: folder) }
        let write = PerfDiagnostics.logWriter(directory: folder)
        write("page=home")
        let text = try String(contentsOf: folder.appendingPathComponent("client-perf.log"), encoding: .utf8)
        #expect(text.hasSuffix(" page=home\n"))
        // A folder that is a file: the line is lost, said once to the unified log, never thrown.
        let blocked = folder.appendingPathComponent("client-perf.log")
        PerfDiagnostics.logWriter(directory: blocked)("page=home")
        #expect(try String(contentsOf: blocked, encoding: .utf8) == text)
    }
}

@MainActor
@Suite(.testWindows)
struct FrameMeterTests {
    @Test func theMeterNotesFramesAgainstTheScreensRate() {
        let probe = RenderProbe()
        let view = FrameMeterView(probe: probe)
        view.note(timestamp: 1)
        view.note(timestamp: 1.05)
        #expect(probe.display == DisplayInfo(size: .zero, scale: 1, framesPerSecond: FrameMeterView.fallbackRate))
        #expect(probe.frames.count == 1 && probe.frames.overBudget == 1)
        #expect(view.hitTest(.zero) == nil)

        let window = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        defer { window.close() }
        window.contentView?.addSubview(view)
        let link = view.link
        #expect(link != nil)
        if let link { view.frame(link) }
        #expect(probe.display?.size == window.frame.size)
        view.removeFromSuperview()
        #expect(view.link == nil)
    }

    @Test func theRepresentableMakesAndEndsItsMeter() {
        let first = RenderProbe()
        let second = RenderProbe()
        let host = NSHostingView(rootView: FrameMeter(probe: first))
        let window = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        host.rootView = FrameMeter(probe: second)
        host.layoutSubtreeIfNeeded()
        let meter = PanelMotionTests.all(FrameMeterView.self, in: host).first
        #expect(meter?.probe === second)
        window.contentView = nil
    }
}

@MainActor
struct DiagnosticsSettingTests {
    @Test func theSwitchIsSavedAndTurnsDiagnosticsOnAndOff() throws {
        let rig = try ShellRig()
        let shell = AppShell(environment: rig.environment())
        #expect(!shell.settings.performanceDiagnostics && !shell.diagnostics.isOn)
        shell.settings.performanceDiagnostics = true
        #expect(shell.diagnostics.isOn)
        #expect(AppPreferences(defaults: rig.scratch.defaults).performanceDiagnostics)
        shell.settings.performanceDiagnostics = false
        #expect(!shell.diagnostics.isOn)
    }

    @Test func theDefaultsKeyTurnsThemOnAtLaunchEvenWithoutAFolder() throws {
        let rig = try ShellRig()
        AppPreferences(defaults: rig.scratch.defaults).performanceDiagnostics = true
        var environment = rig.environment(options: .failure(.invalidHostRoot))
        environment.userLogs = nil
        let shell = AppShell(environment: environment)
        #expect(shell.diagnostics.isOn)
        #expect(shell.diagnosticsLog.folder == nil, "no folder: counting without a log")
        #expect(shell.diagnostics.context(RenderProbe()).link == "local")
        #expect(AppPreferences.performanceDiagnosticsKey == "MissionControl.performanceDiagnostics")
        #expect(PerfDiagnostics.linkName(isRemote: true) == "remote")
    }

    /// On in the app before a role runs the host (as on a laptop), the first line reaches
    /// `client-perf.log` in the user's logs folder a second later: the folder 0700, the
    /// file 0600. Settings shows where, with the home folder as `~`.
    @Test(.timeLimit(.minutes(15))) func theAppsDiagnosticsWriteTheirLog() async throws {
        let rig = try ShellRig()
        var environment = rig.environment()
        environment.home = rig.root.base.path
        let shell = AppShell(environment: environment)
        #expect(shell.role == nil)
        let folder = rig.root.base.appendingPathComponent("user-logs")
        #expect(shell.diagnosticsLog.folder == folder)
        #expect(shell.diagnosticsLog.displayPath == "~/user-logs/client-perf.log")
        shell.settings.performanceDiagnostics = true
        let log = folder.appendingPathComponent("client-perf.log")
        #expect(await eventually { FileManager.default.fileExists(atPath: log.path) })
        #expect(try String(contentsOf: log, encoding: .utf8).contains(" page="))
        shell.settings.performanceDiagnostics = false
        let folderMode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
        let fileMode = try FileManager.default.attributesOfItem(atPath: log.path)[.posixPermissions] as? Int
        #expect(folderMode == 0o700 && fileMode == 0o600)
        #expect(!FileManager.default.fileExists(atPath: rig.root.paths.logsDir.appendingPathComponent("client-perf.log").path))
    }

    /// The host's logs folder while this Mac runs the host; the user's otherwise (a laptop,
    /// no role yet, or no host folder); nowhere without either.
    @Test func theLogGoesToTheHostsFolderOnlyWhereTheHostRuns() {
        let host = URL(fileURLWithPath: "/nonexistent/root/logs")
        let user = DiagnosticsLog.userLogsFolder(library: URL(fileURLWithPath: "/nonexistent/Library"))
        #expect(user.path == "/nonexistent/Library/Logs/Octopod")
        #expect(DiagnosticsLog.folder(role: .host, hostLogs: host, userLogs: user) == host)
        #expect(DiagnosticsLog.folder(role: .both, hostLogs: host, userLogs: user) == host)
        #expect(DiagnosticsLog.folder(role: .client, hostLogs: host, userLogs: user) == user)
        #expect(DiagnosticsLog.folder(role: nil, hostLogs: host, userLogs: user) == user)
        #expect(DiagnosticsLog.folder(role: .both, hostLogs: nil, userLogs: user) == user)
        #expect(DiagnosticsLog.folder(role: .client, hostLogs: host, userLogs: nil) == nil)
        let nowhere = DiagnosticsLog(hostLogs: nil, userLogs: nil, role: { .client }, home: "/Users/someone", revealer: nil)
        #expect(nowhere.file == nil && nowhere.displayPath == nil && nowhere.writer() == nil)
        #expect(DiagnosticsLog.display("/Users/someone/Library/Logs/Octopod/client-perf.log", home: "/Users/someone")
            == "~/Library/Logs/Octopod/client-perf.log")
        #expect(DiagnosticsLog.display("/Users/someone-else/x.log", home: "/Users/someone") == "/Users/someone-else/x.log")
        #expect(DiagnosticsLog.display("/x.log", home: "/") == "/x.log")
        #expect(DiagnosticsLog.display("/x.log", home: "") == "/x.log")
    }

    /// The running role decides: a Studio's shell writes beside the host's own log.
    @Test func aStudioWritesBesideTheHostsLog() async throws {
        let rig = try ShellRig()
        rig.store.save(role: .both, clientConfig: nil)
        let shell = AppShell(environment: rig.environment())
        #expect(shell.role == .both)
        #expect(shell.diagnosticsLog.folder == rig.root.paths.logsDir)
        await shell.shutdown()
    }

    /// Show in Finder selects the log, or its folder before the first line, or the folder
    /// above before the folder exists; with nothing there (or no revealer) nothing opens.
    @Test func showInFinderSelectsTheLogOrTheNearestFolder() {
        let revealer = RevealRecorder()
        let log = DiagnosticsLog(
            hostLogs: nil, userLogs: URL(fileURLWithPath: "/nonexistent/Logs/Octopod"), role: { nil }, home: "",
            revealer: revealer)
        let file = "/nonexistent/Logs/Octopod/client-perf.log"
        for existing in [[file, "/nonexistent/Logs/Octopod"], ["/nonexistent/Logs/Octopod"], ["/nonexistent/Logs"], []] {
            log.reveal(fileExists: existing.contains)
        }
        #expect(revealer.revealed.map { $0.map(\.path) } == [[file], ["/nonexistent/Logs/Octopod"], ["/nonexistent/Logs"]])
        DiagnosticsLog(hostLogs: nil, userLogs: nil, role: { nil }, home: "", revealer: revealer).reveal(fileExists: { _ in true })
        DiagnosticsLog(hostLogs: nil, userLogs: URL(fileURLWithPath: "/nonexistent"), role: { nil }, home: "", revealer: nil)
            .reveal(fileExists: { _ in true })
        #expect(revealer.revealed.count == 3)
    }

    /// Settings shows the log's path beside the switch, and its button reveals it (here the
    /// folder above the log's, since neither exists yet).
    @Test func settingsShowsTheLogAndRevealsIt() throws {
        let rig = try ShellRig()
        var environment = rig.environment()
        environment.home = rig.root.base.path
        let shell = AppShell(environment: environment)
        let page = NSHostingView(rootView: GeneralSettingsPage(shell: shell, settings: shell.settings))
        page.frame = CGRect(x: 0, y: 0, width: 640, height: 900)
        page.layoutSubtreeIfNeeded()
        let path = try #require(shell.diagnosticsLog.displayPath)
        DiagnosticsLogRow(path: path, log: shell.diagnosticsLog).reveal()
        #expect(rig.revealer.revealed.map { $0.map { $0.resolvingSymlinksInPath().path } } == [[rig.root.base.resolvingSymlinksInPath().path]])
    }

    /// While on, the window carries the frame meter (and the probe); off, neither.
    @Test func theWindowCarriesTheMeterOnlyWhileOn() throws {
        let rig = try ShellRig()
        let shell = AppShell(environment: rig.environment())
        let host = NSHostingView(rootView: ShellView(shell: shell))
        host.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        host.layoutSubtreeIfNeeded()
        #expect(PanelMotionTests.all(FrameMeterView.self, in: host).isEmpty)
        shell.settings.performanceDiagnostics = true
        host.layoutSubtreeIfNeeded()
        let meter = PanelMotionTests.all(FrameMeterView.self, in: host).first
        #expect(meter?.probe === shell.diagnostics.probe)
        shell.settings.performanceDiagnostics = false
    }
}

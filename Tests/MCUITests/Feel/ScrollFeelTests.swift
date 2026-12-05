import AppKit
import Foundation
import MCClient
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// FEEL3: scrolling a long conversation on a laptop draws and measures nothing outside the
/// conversation, writes observed state only when something shown changes, asks the Studio
/// for nothing, and fits a 120 Hz frame. The app's own path, as in `IdleClientTests`: a
/// `HostConnection` over a pretend link (`IdleStudio`) into an `AppCoordinator` and the
/// window's `RootView`, its hosting view sizing the window's minimum as the app's does
/// (`sizingOptions = [.minSize]`), in a stack as the `Window` scene holds it (FEEL4: the
/// stack asks the root's alignment guides). A `RenderProbe` counts.
@MainActor
@Suite(.testWindows, .serialized)
struct ScrollFeelTests {
    static let session = IdleClientTests.session
    /// What may never be drawn while the conversation scrolls.
    static let outside: [RenderProbe.Site] = [
        .sidebar, .sessionsBoard, .sessionView, .sessionHeader, .gitChip, .projectBadge, .composer,
    ]

    /// `count` items: user messages, replies with a heading, a list and a code block (each
    /// naming a file), and tool calls, in turn.
    static func history(_ count: Int) -> [TimelineItem] {
        TimelineFixtures.long(count: count).enumerated().map { index, item in
            guard index % 4 == 1 else { return item }
            return TimelineFixtures.assistant(
                item.id, TimeInterval(index * 3), LongConversation.opening + "\n\nSee `Sources/App/File\(index).swift`.")
        }
    }

    struct Client {
        let model: AppModel
        let link: IdleStudio
        let coordinator: AppCoordinator
        let running: Task<Void, Never>
        let window: NSWindow
        let host: LayoutCountingHost
        let probe: RenderProbe
        let scroll: NSScrollView

        func stop() async {
            await coordinator.stop()
            await running.value
        }
    }

    /// `count` items as `history`, with a table in every third reply: a narrow one, one wider
    /// than the conversation (it scrolls sideways) and one longer than the 20 rows shown.
    static func historyWithTables(_ count: Int) -> [TimelineItem] {
        let tables = [TableSamples.narrow, TableSamples.wide, TableSamples.long]
        return history(count).enumerated().map { index, item in
            guard index % 12 == 5 else { return item }
            return TimelineFixtures.assistant(
                item.id, TimeInterval(index * 3), "Results:\n\n" + tables[(index / 12) % tables.count] + "\n\nDone.")
        }
    }

    static func client(
        remote: Bool, scale: CGFloat, answerDelay: Duration = .zero, history items: [TimelineItem] = history(400)
    ) async throws -> Client {
        let clock = FeelClock()
        let model = AppModel(now: clock.now, clock: { clock.now })
        let linkClock = LinkClock(stepPerRead: .microseconds(1))
        let link = IdleStudio(session: session, clock: linkClock, history: items, answerDelay: answerDelay)
        let coordinator = AppCoordinator(
            role: remote ? .client : .host, model: model,
            makeConnection: { _ in
                HostConnection(
                    makeChannel: { link }, heartbeat: IdleClientTests.beat, legacyHeartbeat: IdleClientTests.beat,
                    now: { linkClock.next() })
            },
            host: nil,
            notifications: NotificationRouter(center: FakeNotificationCenter(), model: model, isAppActive: { false }, onOpen: {}))
        let running = Task { await coordinator.start() }
        try #require(await eventually { model.connection == .connected && !model.sessions.isEmpty })
        let probe = RenderProbe()
        model.probe = probe
        model.openLiveView(sessionId: session.id)
        let host = LayoutCountingHost(
            rootView: MinimumSizeTests.inSceneStack(
                RootView(model: model, terminalHost: remote ? IdleClientTests.studio : nil)
                    .environment(\.terminalLauncher, .inert)
                    .environment(\.terminalSurface, .preview)
                    .environment(\.renderProbe, probe)))
        host.sizingOptions = [.minSize]
        let rect = CGRect(origin: .zero, size: IdleClientTests.size)
        let window: NSWindow = scale > 1
            ? RetinaTestWindow(contentRect: rect, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            : TestWindow(contentRect: rect, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        try #require(await eventually { probe.count(.timelineRow) > 0 && PanelMotionTests.conversation(in: window) != nil })
        let scroll = try #require(PanelMotionTests.conversation(in: window))
        await IdleClientTests.settle(host)
        return Client(
            model: model, link: link, coordinator: coordinator, running: running, window: window, host: host, probe: probe,
            scroll: scroll)
    }

    /// Scrolls the conversation by `step` points (up when negative) once per frame, `frames`
    /// times, as a trackpad does; the main thread's time for the frames' work.
    @discardableResult
    static func scroll(_ client: Client, by step: CGFloat, frames: Int) async -> Duration {
        var work = Duration.zero
        for _ in 0..<frames {
            let start = PerfHarness.threadTime()
            let clip = client.scroll.contentView
            let bottom = (client.scroll.documentView?.frame.height ?? 0) - clip.bounds.height
            clip.scroll(to: NSPoint(x: 0, y: min(max(0, clip.bounds.origin.y + step), bottom)))
            client.scroll.reflectScrolledClipView(clip)
            client.host.layoutSubtreeIfNeeded()
            work += PerfHarness.threadTime() - start
            try? await Task.sleep(for: .milliseconds(4))
        }
        return work
    }

    /// The conversation's own width: the only width it is ever measured at.
    static func listWidth(_ client: Client) -> CGFloat {
        client.scroll.frame.width
    }

    // MARK: Scrolling

    /// Scrolling up through hundreds of rows (code blocks included) and back down draws
    /// nothing outside the conversation (sidebar, board, session view, header, Git chip,
    /// project badge, composer), measures the conversation only at its own width (never for
    /// the window's minimum), and fits a 120 Hz frame. At 1× and 2×, remote and local.
    @Test(.timeLimit(.minutes(15)), arguments: [(true, 1.0), (true, 2.0), (false, 2.0)])
    func scrollingDrawsNothingOutsideTheConversation(remote: Bool, scale: CGFloat) async throws {
        let client = try await Self.client(remote: remote, scale: scale)
        client.probe.reset()
        let up = await Self.scroll(client, by: -60, frames: 90)
        let down = await Self.scroll(client, by: 60, frames: 90)
        await IdleClientTests.settle(client.host)
        for site in Self.outside {
            #expect(client.probe.count(site) == 0, "\(site) drawn \(client.probe.count(site)) times while scrolling")
        }
        #expect(client.probe.count(.timelineRow) > 0, "rows came into view")
        let width = Self.listWidth(client)
        #expect(client.probe.sizings.allSatisfy { $0.width == width }, "sized at \(client.probe.sizings)")
        // Per frame, at 120 Hz: 8 ms (times the gate's headroom).
        let perFrame = (up + down) / 180
        #expect(perFrame <= FeelBudget.allowed(FeelBudget.promotionFrame), "main thread per frame: \(perFrame)")
        await client.stop()
    }

    /// TBL1: a conversation with tables (narrow, wide and long) scrolls within the same
    /// budget: the tables' grids were measured once per width when their rows came into
    /// view, nothing outside the conversation is drawn, and the conversation is measured at
    /// its own width only.
    @Test(.timeLimit(.minutes(15)))
    func scrollingTablesStaysWithinTheFrameBudget() async throws {
        let client = try await Self.client(remote: true, scale: 2, history: Self.historyWithTables(400))
        client.probe.reset()
        let up = await Self.scroll(client, by: -60, frames: 90)
        let down = await Self.scroll(client, by: 60, frames: 90)
        await IdleClientTests.settle(client.host)
        for site in Self.outside {
            #expect(client.probe.count(site) == 0, "\(site) drawn \(client.probe.count(site)) times while scrolling")
        }
        let width = Self.listWidth(client)
        #expect(client.probe.sizings.allSatisfy { $0.width == width }, "sized at \(client.probe.sizings)")
        let perFrame = (up + down) / 180
        #expect(perFrame <= FeelBudget.allowed(FeelBudget.promotionFrame), "main thread per frame: \(perFrame)")
        await client.stop()
    }

    /// Following stops and starts again (the pill comes and goes) five times: each change
    /// lays the conversation out again, never the window at its minimum size, and draws
    /// nothing outside the conversation.
    @Test(.timeLimit(.minutes(15)))
    func aFollowChangeNeverMeasuresTheWindowAgain() async throws {
        let client = try await Self.client(remote: true, scale: 2)
        client.probe.reset()
        for _ in 0..<5 {
            client.model.conversationScrolled(distanceFromBottom: 500, byUser: true, in: Self.session.id)
            await IdleClientTests.settle(client.host)
            client.model.conversationJumpedToLatest(in: Self.session.id)
            await IdleClientTests.settle(client.host)
        }
        let width = Self.listWidth(client)
        #expect(!client.probe.sizings.isEmpty)
        #expect(client.probe.sizings.allSatisfy { $0.width == width }, "sized at \(client.probe.sizings)")
        #expect(client.probe.writes[.conversationScrolled] == 5)
        for site in Self.outside {
            #expect(client.probe.count(site) == 0, "\(site) drawn \(client.probe.count(site)) times")
        }
        await client.stop()
    }

    // MARK: The remote link

    /// Over a slow link (60 ms each way), scrolling up through the history asks the Studio
    /// for no timeline at all, lists the session's files at most once (the chips' refresh),
    /// applies no timeline update, and the reading place holds when the listing lands.
    @Test(.timeLimit(.minutes(15)))
    func scrollingUpThroughHistoryAsksTheStudioForNothing() async throws {
        let client = try await Self.client(remote: true, scale: 2, answerDelay: .milliseconds(60))
        let before = client.link.requests.count
        client.probe.reset()
        await Self.scroll(client, by: -80, frames: 120)
        let place = client.scroll.contentView.bounds.origin.y
        let height = client.scroll.documentView?.frame.height
        try await Task.sleep(for: .milliseconds(300))
        await IdleClientTests.settle(client.host)
        let requests = Array(client.link.requests.dropFirst(before))
        #expect(!requests.contains("watchTimeline"), "requests: \(requests)")
        #expect(requests.filter { $0 == "listArtifacts" }.count <= 1, "requests: \(requests)")
        #expect(Set(requests).count == requests.count, "a request sent twice: \(requests)")
        #expect(client.probe.timelineUpdates == 0)
        #expect(client.probe.messages.sent.values.reduce(0, +) == requests.count)
        #expect(client.scroll.contentView.bounds.origin.y == place, "the reading place moved")
        #expect(client.scroll.documentView?.frame.height == height)
        for site in Self.outside {
            #expect(client.probe.count(site) == 0, "\(site) drawn \(client.probe.count(site)) times")
        }
        await client.stop()
    }

    // MARK: The window

    /// The window's minimum is 960 × 620 without the window being measured for it, and the
    /// window still resizes: the content takes every size it is given.
    @Test(.timeLimit(.minutes(15)))
    func theWindowKeepsItsMinimumAndResizes() async throws {
        let client = try await Self.client(remote: true, scale: 2)
        #expect(client.window.contentMinSize == RootView.minimumSize, "\(client.window.contentMinSize) \(client.window.minSize) \(client.host.fittingSize)")
        for size in [CGSize(width: 1_440, height: 900), CGSize(width: 980, height: 640), CGSize(width: 1_900, height: 1_100)] {
            client.window.setContentSize(size)
            client.host.layoutSubtreeIfNeeded()
            #expect(client.host.frame.size == size)
            #expect(client.scroll.frame.width > 0)
        }
        await client.stop()
    }
}

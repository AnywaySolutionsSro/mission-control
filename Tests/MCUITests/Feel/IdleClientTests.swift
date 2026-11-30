import AppKit
import Foundation
import MCClient
import MCProtocol
import Synchronization
import SwiftUI
import Testing
@testable import MCUI

/// FEEL2: a laptop client on the Sessions page does no work while the Studio's agents are
/// idle, and draws a streaming reply at most once per frame. The app's own path is used: a
/// `HostConnection` over a pretend remote link (`IdleStudio`) that announces pings and
/// acknowledgements, answers every ping and every Git refresh, into an `AppCoordinator` and
/// the window's `RootView`. A `RenderProbe` counts the watched views' `body` evaluations.
@MainActor
@Suite(.testWindows, .serialized)
struct IdleClientTests {
    static let session = Fixtures.session("s-c333", project: "atelier", status: .idle, age: 10, task: "Read the long log")
    static let studio = HostAddress("studio.local")
    static let size = CGSize(width: 1_200, height: 760)
    /// Fast beats: a heartbeat every 40 ms, so a second carries what a minute does live.
    static let beat = Heartbeat(interval: .milliseconds(40), silenceLimit: .seconds(3600), probeTimeout: .seconds(3600))

    /// The window and everything that drives it.
    struct Client {
        let model: AppModel
        let link: IdleStudio
        let coordinator: AppCoordinator
        let running: Task<Void, Never>
        let window: NSWindow
        let host: LayoutCountingHost
        let probe: RenderProbe
        let clock: FeelClock

        func stop() async {
            await coordinator.stop()
            await running.value
        }
    }

    static func client(remote: Bool, scale: CGFloat) async throws -> Client {
        let clock = FeelClock()
        let model = AppModel(now: clock.now, clock: { clock.now })
        let link = IdleStudio(session: session)
        // The link's clock moves a microsecond per look: every round trip differs a little,
        // as live, and the sidebar always shows it as "<1 ms" (a pass would be for nothing).
        let linkClock = LinkClock()
        let center = FakeNotificationCenter()
        let coordinator = AppCoordinator(
            role: remote ? .client : .host, model: model,
            makeConnection: { _ in
                HostConnection(makeChannel: { link }, heartbeat: beat, legacyHeartbeat: beat, now: { linkClock.next() })
            },
            host: nil, notifications: NotificationRouter(center: center, model: model, isAppActive: { false }, onOpen: {}))
        let running = Task { await coordinator.start() }
        try #require(await eventually { model.connection == .connected && !model.sessions.isEmpty })
        model.openLiveView(sessionId: session.id)
        let probe = RenderProbe()
        let host = LayoutCountingHost(
            rootView: AnyView(
                RootView(model: model, terminalHost: remote ? studio : nil)
                    .environment(\.terminalLauncher, .inert)
                    .environment(\.terminalSurface, .preview)
                    .environment(\.renderProbe, probe)))
        let window: NSWindow = scale > 1
            ? RetinaTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
            : TestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        try #require(await eventually { probe.count(.timelineRow) > 0 })
        return Client(
            model: model, link: link, coordinator: coordinator, running: running, window: window, host: host, probe: probe,
            clock: clock)
    }

    /// Waits until the window has held still (no layout pass) for `quiet` main-loop turns.
    static func settle(_ host: LayoutCountingHost, quiet: Int = 30) async {
        var last = host.layouts
        var still = 0
        _ = await eventually {
            still = host.layouts == last ? still + 1 : 0
            last = host.layouts
            return still >= quiet
        }
    }

    /// An idle minute of a live link: heartbeats with their pongs and round trips, the
    /// app's clock ticking every second, and Git refreshes answered with fresh facts.
    static func idle(_ client: Client, seconds: Int = 12) async {
        let latencies = client.link.pongs
        for _ in 0..<seconds {
            client.clock.advance(1)
            client.model.tick()
            try? await Task.sleep(for: .milliseconds(80))
        }
        // Proof that the heartbeat ran: round trips arrived while the window watched.
        _ = await eventually { client.link.pongs >= latencies + 10 }
    }

    // MARK: Idle

    /// Heartbeats, acknowledgements, round trips, the clock and Git refreshes draw nothing of
    /// the session: not its view, its conversation, its rows or the board, and not the
    /// sidebar. Run for a laptop (remote) and the Studio (local), at 1× and 2×.
    @Test(.timeLimit(.minutes(15)), arguments: [(true, 1.0), (true, 2.0), (false, 1.0), (false, 2.0)])
    func idleTrafficDrawsNothingOfTheSession(remote: Bool, scale: CGFloat) async throws {
        let client = try await Self.client(remote: remote, scale: scale)
        await Self.settle(client.host)
        client.probe.reset()
        await Self.idle(client)
        await Self.settle(client.host)
        for site in [RenderProbe.Site.sessionView, .sessionsBoard, .conversationBody, .conversationList, .timelineRow, .sidebar] {
            #expect(client.probe.count(site) == 0, "\(site) drawn \(client.probe.count(site)) times while idle")
        }
        #expect(client.model.latency != nil)
        await client.stop()
    }

    /// Once idle, the window is never laid out again: no pass in a whole second of
    /// heartbeats. The pongs are held for that second, so the round trip the sidebar shows
    /// (which a pass may draw) stays as it is; the pings and their acknowledgements go on.
    @Test(.timeLimit(.minutes(15)), arguments: [(true, 1.0), (true, 2.0), (false, 2.0)])
    func anIdleWindowSettlesToNoLayoutAtAll(remote: Bool, scale: CGFloat) async throws {
        let client = try await Self.client(remote: remote, scale: scale)
        client.link.holdsPongs(true)
        await Self.settle(client.host)
        // A pass already asked for (a row's settled mentions, the list's last scroll) may come.
        try await Task.sleep(for: .seconds(1))
        let before = client.host.layouts
        let pings = client.link.pings
        client.probe.reset()
        try await Task.sleep(for: .seconds(1))
        #expect(client.link.pings >= pings + 5, "the heartbeat went on")
        #expect(client.host.layouts == before, "\(client.host.layouts - before) layout passes in an idle second")
        #expect(client.probe.counts.isEmpty, "drawn: \(client.probe.counts)")
        client.link.holdsPongs(false)
        await client.stop()
    }

    /// Benchmark: two seconds of answered heartbeats (about fifty round trips, each a
    /// latency the model hears, each shown as "<1 ms") lay the window out not once, and cost
    /// the main thread a few milliseconds in all (budget: 20 ms, times the gate's headroom).
    @Test(.timeLimit(.minutes(15)))
    func heartbeatsCostTheMainThreadAlmostNothing() async throws {
        let client = try await Self.client(remote: true, scale: 2)
        await Self.settle(client.host)
        try await Task.sleep(for: .seconds(1))
        let layouts = client.host.layouts
        let pongs = client.link.pongs
        let start = PerfHarness.threadTime()
        try await Task.sleep(for: .seconds(2))
        let cost = PerfHarness.threadTime() - start
        #expect(client.link.pongs >= pongs + 10, "the heartbeat ran")
        #expect(client.host.layouts == layouts, "\(client.host.layouts - layouts) passes for \(client.link.pongs - pongs) pongs")
        #expect(cost <= FeelBudget.allowed(.milliseconds(20)), "main thread: \(cost)")
        await client.stop()
    }

    // MARK: Streaming

    /// A reply streamed in small pieces, faster than frames, redraws the conversation at
    /// most once per frame (plus the first, which passes at once).
    @Test(.timeLimit(.minutes(15)))
    func aStreamedReplyDrawsTheConversationAtMostOncePerFrame() async throws {
        let client = try await Self.client(remote: true, scale: 2)
        await Self.settle(client.host)
        client.probe.reset()
        let start = ContinuousClock.now
        var text = ""
        for piece in 0..<240 {
            text += "word\(piece) "
            client.link.push(.timeline(
                sessionId: Self.session.id, items: [TimelineFixtures.assistant("x-live", 99, text)], reset: false))
            if piece % 8 == 0 {
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        #expect(await eventually { client.model.timelines[Self.session.id]?.visibleRows.last?.id == "x-live" })
        _ = await eventually {
            if case .assistant(_, _, let shown) = client.model.timelines[Self.session.id]?.visibleRows.last {
                return shown == text
            }
            return false
        }
        let frames = (ContinuousClock.now - start) / FeelBudget.frame
        let drawn = client.probe.count(.conversationList)
        #expect(drawn >= 1)
        #expect(Double(drawn) <= frames + 2, "\(drawn) conversation draws in \(frames) frames")
        // Not the session view around it (its header, Now card and composer).
        #expect(client.probe.count(.sessionView) == 0)
        #expect(client.probe.count(.sessionsBoard) == 0)
        await client.stop()
    }

    // MARK: Git refresh

    /// The header keeps its Git facts fresh once: sizing the window across the widths where
    /// the header drops the task or the project (its `ViewThatFits` builds its choices
    /// again) never asks the Studio again.
    @Test(.timeLimit(.minutes(15)))
    func resizingTheHeaderNeverAsksForGitFactsAgain() async throws {
        let client = try await Self.client(remote: true, scale: 2)
        #expect(await eventually { client.link.gitRefreshes == 1 })
        for width in stride(from: 1_060.0, through: 1_440.0, by: 0.75) {
            client.window.setContentSize(CGSize(width: width, height: Self.size.height))
            client.host.layoutSubtreeIfNeeded()
        }
        await Self.settle(client.host)
        #expect(client.link.gitRefreshes == 1)
        await client.stop()
    }
}

/// A clock that moves one microsecond each time it is read.
final class LinkClock: Sendable {
    private let start = ContinuousClock.now
    private let reads = Mutex(0)

    func next() -> ContinuousClock.Instant {
        start + .microseconds(reads.withLock { reads in
            reads += 1
            return reads
        })
    }
}

/// A test window on a Retina display: AppKit rounds frames to half points, as on a MacBook.
final class RetinaTestWindow: TestWindow {
    override var backingScaleFactor: CGFloat { 2 }
}

/// The window's root view, counting its layout passes.
final class LayoutCountingHost: NSHostingView<AnyView> {
    private(set) var layouts = 0

    override func layout() {
        layouts += 1
        super.layout()
    }
}

/// A Studio over a remote link while its agents are idle: it announces pings and
/// acknowledgements, answers each ping with its pong at once, each Git refresh with fresh
/// facts, and each watch with the session's conversation.
final class IdleStudio: ByteChannel, Sendable {
    static let features = #""snapshot":{"features":["ping","linkAck","adaptiveAck","structuredSessions"],"#
    private let stream: AsyncThrowingStream<Data, any Error>
    private let input: AsyncThrowingStream<Data, any Error>.Continuation
    private let session: SessionInfo
    private let counts = Mutex<(pings: Int, pongs: Int, git: Int, holding: Bool)>((0, 0, 0, false))

    init(session: SessionInfo) {
        (stream, input) = AsyncThrowingStream.makeStream()
        self.session = session
    }

    var pings: Int { counts.withLock { $0.pings } }
    var pongs: Int { counts.withLock { $0.pongs } }

    /// While true, pings are counted and not answered.
    func holdsPongs(_ holding: Bool) {
        counts.withLock { $0.holding = holding }
    }
    var gitRefreshes: Int { counts.withLock { $0.git } }

    func lines() -> AsyncThrowingStream<Data, any Error> { stream }

    func write(_ data: Data) async throws {
        let message = try LineCodec.decode(ClientMessage.self, from: data.dropLast())
        switch message {
        case .hello:
            let line = try LineCodec.encode(ServerMessage.event(seq: 1, .snapshot(sessions: [session], pending: [])))
            let text = String(decoding: line.dropLast(), as: UTF8.self)
                .replacingOccurrences(of: #""snapshot":{"#, with: Self.features)
            input.yield(Data(text.utf8))
        case .ping(let nonce):
            let answers = counts.withLock { counts in
                counts.pings += 1
                counts.pongs += counts.holding ? 0 : 1
                return !counts.holding
            }
            if answers {
                push(.pong(nonce: nonce))
            }
        case .gitStatus(let target):
            counts.withLock { $0.git += 1 }
            push(.gitInfo(GitFixtures.info(target, worktree: nil)))
        case .watchTimeline(let sessionId, _):
            let items = (0..<30).map { TimelineFixtures.assistant("r-\($0)", TimeInterval($0), "Row \($0). A reply long enough to wrap once.") }
            push(.timeline(sessionId: sessionId, items: items, reset: true))
        default:
            break
        }
    }

    func close() async {
        input.finish()
    }

    func push(_ message: ServerMessage) {
        input.yield(try! LineCodec.encode(message).dropLast())
    }
}

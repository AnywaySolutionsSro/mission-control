import Foundation
import MCProtocol
@testable import MCHost

/// One run of the soak's host: the Claude driver over a `SoakTransport`, the live timeline
/// the engine keeps for it (`LiveTimeline`) and the `TimelineService` its clients watch.
/// Events are taken as the engine takes them (`HostEngine.feedTimeline`): items stored at
/// once, streamed text when `LiveTimeline` returns it, with the flush the engine schedules
/// run as soon as the virtual clock says it is due.
final class SoakHost {
    static let info = SessionInfo(
        id: Soak.sessionId, name: "soak", projectPath: "/tmp/octopod-soak", status: .working,
        lastActivity: Date(timeIntervalSince1970: 0), task: nil, agent: .claude)

    let session: ClaudeSession
    let transport: SoakTransport
    let timeline: TimelineService
    private let clock: VirtualClock
    private var live = LiveTimeline()
    private var events: AsyncStream<AgentEvent>.Iterator

    private init(session: ClaudeSession, transport: SoakTransport, timeline: TimelineService, clock: VirtualClock) {
        self.session = session
        self.transport = transport
        self.timeline = timeline
        self.clock = clock
        events = session.events.makeAsyncIterator()
    }

    /// The first host: it launches the agent.
    static func launch(
        broker: SoakBroker, clock: VirtualClock, seed: [TimelineItem], settings: TimelineService.Settings = .init()
    ) async throws -> SoakHost {
        try await start(broker.connect(replaying: false), clock: clock, seed: seed, settings: settings)
    }

    /// A later host: it attaches, and the driver restores from the journal's replay.
    static func attach(broker: SoakBroker, clock: VirtualClock, seed: [TimelineItem]) async throws -> SoakHost {
        try await start(broker.connect(replaying: true), clock: clock, seed: seed, settings: .init())
    }

    private static func start(
        _ transport: SoakTransport, clock: VirtualClock, seed: [TimelineItem], settings: TimelineService.Settings
    ) async throws -> SoakHost {
        let session = ClaudeSession(
            spec: SessionHarness.spec(), transport: transport, clock: { clock.date }, requestTimeout: .seconds(30),
            writeTimeout: .seconds(30), log: { _ in })
        // The service's own timers never fire: the soak pushes (`flush`) on its own clock.
        let timeline = TimelineService(
            settings: settings, sleep: { _ in try await Task.sleep(for: .seconds(86_400)) }, now: { clock.instant }, log: { _ in })
        if !seed.isEmpty { await timeline.seed(sessionId: Soak.sessionId, history: seed) }
        try await session.start()
        return SoakHost(session: session, transport: transport, timeline: timeline, clock: clock)
    }

    /// Takes events until one matches `isLast`; `onDelta` runs for each delta before the
    /// engine's flush is checked.
    func drain(until isLast: (AgentEvent) -> Bool, onDelta: () -> Void = {}) async throws {
        while let event = await events.next() {
            if case .textDelta = event { onDelta() }
            await take(event)
            if isLast(event) { return }
        }
        throw SoakFailure.eventsEnded
    }

    /// Takes events until the driver asks for approval, and returns the request.
    func drainApproval() async throws -> ApprovalRequest {
        var request: ApprovalRequest?
        try await drain { event in
            if case .approval(let asked) = event { request = asked }
            return request != nil
        }
        return request!
    }

    /// After a restore: takes events until the request `id` is shown again.
    func openApproval(_ id: AgentRequestID) async throws -> ApprovalRequest {
        var request: ApprovalRequest?
        try await drain { event in
            if case .approval(let asked) = event, asked.id == id { request = asked }
            return request != nil
        }
        return request!
    }

    private func take(_ event: AgentEvent) async {
        let now = clock.date
        var items = live.apply(event, at: now)
        if case .textDelta = event, items.isEmpty { items = live.flush(at: now) }
        await store(items)
    }

    /// The engine's flush when its interval has run out, and a push to every watcher.
    func flush() async {
        await store(live.flush(at: clock.date.addingTimeInterval(LiveTimeline.flushInterval)))
        await timeline.tick(Soak.sessionId)
    }

    private func store(_ items: [TimelineItem]) async {
        guard !items.isEmpty else { return }
        await timeline.ingest(sessionId: Soak.sessionId, items: items, reset: false)
    }

    /// The app quits: the driver lets go of the broker, the timeline stops pushing.
    func quit() async {
        await session.detach()
        await timeline.remove(sessionId: Soak.sessionId)
    }
}

enum SoakFailure: Error {
    case eventsEnded
}

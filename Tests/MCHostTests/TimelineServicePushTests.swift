import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A clock the test moves by hand.
private final class ManualClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { instant.withLock { $0 } }
    func advance(_ duration: Duration) { instant.withLock { $0 += duration } }
}

/// A client whose outbox holds `capacity` messages; past that, delivery fails.
private final class SlowClient: Sendable {
    private let state = Mutex<[ServerMessage]>([])
    let capacity: Int
    let id = UUID()

    init(capacity: Int) {
        self.capacity = capacity
    }

    var messages: [ServerMessage] { state.withLock { $0 } }

    var client: TimelineClient {
        TimelineClient(id: id) { [self] message in
            state.withLock { messages in
                guard messages.count < capacity else { return false }
                messages.append(message)
                return true
            }
        }
    }
}

/// F4: the engine feeds a structured session's timeline itself (`seed`, `ingest`); no
/// transcript is read for it. Watchers see the same messages as for a tailed transcript,
/// paced the same way.
@Suite struct TimelineServicePushTests {
    private static let at = Date(timeIntervalSince1970: 1_800_000_000)
    private static let pace = TimelineService.Settings().pushInterval

    private func item(_ id: String, _ text: String = "x") -> TimelineItem {
        TimelineItem(id: id, at: Self.at, kind: .assistantText(text: text))
    }

    private func withService(_ body: (TranscriptDir, TimelineService, ManualClock) async throws -> Void) async throws {
        let dir = try TranscriptDir()
        defer { dir.cleanup() }
        let clock = ManualClock()
        let transcript = dir.transcript
        let service = TimelineService(
            roots: [.claude: dir.root], locate: { _ in transcript }, makeParser: { _ in FakeParser() },
            sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }, now: { clock.now }, log: { _ in })
        try await body(dir, service, clock)
        await service.remove(sessionId: "s-1")
    }

    @Test func anIngestReachesAnIdleWatcherAtOnce() async throws {
        try await withService { _, service, clock in
            await service.ingest(sessionId: "s-1", items: [item("a")], reset: false)
            let client = TimelineRecorder()
            await service.watch(timelineSession(), after: nil, client: client.client)
            #expect(client.messages == [.timeline(sessionId: "s-1", items: [item("a")], reset: true)])
            clock.advance(Self.pace)
            await service.ingest(sessionId: "s-1", items: [item("b"), item("a", "grown")], reset: false)
            #expect(client.messages.last == .timeline(sessionId: "s-1", items: [item("b"), item("a", "grown")], reset: false))
        }
    }

    @Test func aBusyWatcherGetsAtMostOneMessagePerInterval() async throws {
        try await withService { _, service, clock in
            let client = TimelineRecorder()
            await service.watch(timelineSession(), after: nil, client: client.client)
            // Within the interval of the watch's answer: left to the tick.
            await service.ingest(sessionId: "s-1", items: [item("a")], reset: false)
            #expect(client.batches.map(\.ids) == [[]])
            await service.tick("s-1")
            #expect(client.batches.map(\.ids) == [[], ["a"]])
            clock.advance(Self.pace)
            await service.ingest(sessionId: "s-1", items: [item("b")], reset: false)
            await service.ingest(sessionId: "s-1", items: [item("c")], reset: false)
            #expect(client.batches.map(\.ids) == [[], ["a"], ["b"]])
            // Ingest just pushed: a tick within the interval leaves the watcher alone, a later
            // one sends.
            await service.tick("s-1")
            #expect(client.batches.count == 3)
            clock.advance(Self.pace)
            await service.tick("s-1")
            #expect(client.batches.last?.ids == ["c"])
            // After a tick's own message, the next tick need not wait.
            await service.ingest(sessionId: "s-1", items: [item("d")], reset: false)
            await service.tick("s-1")
            #expect(client.batches.last?.ids == ["d"])
        }
    }

    @Test func aBurstAgainstASlowWatcherNeitherOverflowsNorDisconnects() async throws {
        try await withService { _, service, clock in
            let slow = SlowClient(capacity: 3)
            await service.watch(timelineSession(), after: nil, client: slow.client)
            clock.advance(Self.pace)
            for index in 0..<10_000 {
                await service.ingest(sessionId: "s-1", items: [item("m\(index)")], reset: false)
            }
            // The answer to its watch, then one push; the rest waits (and, past the store's
            // size, becomes a reset).
            #expect(slow.messages.count == 2)
            #expect(await service.watcherCount("s-1") == 1)
            await service.tick("s-1")
            #expect(slow.messages.count == 2)   // ingest pushed within the interval
            clock.advance(Self.pace)
            await service.tick("s-1")
            #expect(slow.messages.count == 3)
            guard case .timeline(_, let items, let reset) = slow.messages.last else { Issue.record("no timeline"); return }
            #expect(reset)
            #expect(items.count == TimelineService.Settings().maxItemsPerMessage)
            #expect(await service.watcherCount("s-1") == 1)
        }
    }

    @Test func aFedSessionReadsNoTranscript() async throws {
        try await withService { dir, service, _ in
            try dir.append("t1 from-transcript\n")
            await service.ingest(sessionId: "s-1", items: [item("a")], reset: false)
            let client = TimelineRecorder()
            await service.watch(timelineSession(), after: nil, client: client.client)
            await service.tick("s-1")
            #expect(client.batches.map(\.ids) == [["a"]])
            #expect(await service.excerpts(of: timelineSession(), limit: 5) == ["Agent: x"])
            #expect(await service.move(timelineSession(), to: dir.transcript.path) == false)
            await service.tick("s-1")
            #expect(client.batches.map(\.ids) == [["a"]])
        }
    }

    @Test func aWatchedTranscriptStopsBeingReadOnceTheSessionIsFed() async throws {
        try await withService { dir, service, clock in
            try dir.append("t1 read\n")
            let client = TimelineRecorder()
            await service.watch(timelineSession(), after: nil, client: client.client)
            #expect(client.batches.map(\.ids) == [["t1"]])
            clock.advance(Self.pace)
            await service.ingest(sessionId: "s-1", items: [item("live")], reset: false)
            try dir.append("t2 never\n")
            await service.tick("s-1")
            await service.tick("s-1")
            #expect(client.batches.map(\.ids) == [["t1"], ["live"]])
        }
    }

    @Test func seedThenIngestKeepsOrder() async throws {
        try await withService { _, service, _ in
            await service.ingest(sessionId: "s-1", items: [item("stale")], reset: false)
            await service.seed(sessionId: "s-1", history: [item("h1"), item("h2")])
            await service.ingest(sessionId: "s-1", items: [item("live"), item("h1", "edited")], reset: false)
            let client = TimelineRecorder()
            await service.watch(timelineSession(), after: nil, client: client.client)
            #expect(client.messages == [.timeline(sessionId: "s-1", items: [item("h1", "edited"), item("h2"), item("live")], reset: true)])
        }
    }

    @Test func aResetIngestReplacesWhatWatchersHave() async throws {
        try await withService { _, service, clock in
            let client = TimelineRecorder()
            await service.seed(sessionId: "s-1", history: [item("a")])
            await service.watch(timelineSession(), after: nil, client: client.client)
            clock.advance(Self.pace)
            await service.ingest(sessionId: "s-1", items: [item("b")], reset: true)
            #expect(client.batches.map(\.ids) == [["a"], ["b"]])
            #expect(client.batches.map(\.reset) == [true, true])
        }
    }

    @Test func aWatcherThatCannotTakeAPushIsDropped() async throws {
        try await withService { _, service, clock in
            let client = TimelineRecorder()
            await service.watch(timelineSession(), after: nil, client: client.client)
            client.refuse()
            clock.advance(Self.pace)
            await service.ingest(sessionId: "s-1", items: [item("a")], reset: false)
            #expect(await service.watcherCount("s-1") == 0)
        }
    }

    @Test func unknownAndOversizedItemsAreNotStored() async throws {
        try await withService { _, service, _ in
            let unknown = TimelineItem(id: "u", at: Self.at, kind: .unknown)
            let huge = item("big", String(repeating: "\"", count: 600 << 10))
            await service.ingest(sessionId: "s-1", items: [unknown, huge, item("a")], reset: false)
            #expect(await service.itemCount("s-1") == 1)
        }
    }

    @Test func aStreamedMessageAtItsCapIsStored() async throws {
        try await withService { _, service, _ in
            // Quotes encode as two bytes each: the worst a sanitized message can grow to.
            let capped = item("m", String(repeating: "\"", count: LiveTimeline.maxTextBytes))
            await service.ingest(sessionId: "s-1", items: [capped], reset: false)
            #expect(await service.itemCount("s-1") == 1)
        }
    }

    @Test func theStoreStaysBounded() async throws {
        try await withService { _, service, _ in
            let items = (0..<10_000).map { item("m\($0)") }
            await service.ingest(sessionId: "s-1", items: items, reset: false)
            let count = try #require(await service.itemCount("s-1"))
            #expect(count <= TimelineService.Settings().maxItems)
        }
    }
}

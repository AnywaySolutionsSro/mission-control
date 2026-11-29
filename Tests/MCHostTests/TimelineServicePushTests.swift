import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// F4: the engine feeds a structured session's timeline itself (`seed`, `ingest`); no
/// transcript is read for it. Watchers see the same messages as for a tailed transcript.
@Suite struct TimelineServicePushTests {
    private static let at = Date(timeIntervalSince1970: 1_800_000_000)

    private func item(_ id: String, _ text: String = "x") -> TimelineItem {
        TimelineItem(id: id, at: Self.at, kind: .assistantText(text: text))
    }

    private func withService(
        settings: TimelineService.Settings = TimelineService.Settings(),
        _ body: (TimelineService) async throws -> Void
    ) async throws {
        let dir = try TranscriptDir()
        defer { dir.cleanup() }
        try await body(manualService(dir, settings: settings))
    }

    @Test func anIngestReachesAWatcherAtOnce() async throws {
        try await withService { service in
            await service.ingest(sessionId: "s-1", items: [item("a")], reset: false)
            let client = TimelineRecorder()
            await service.watch(timelineSession(), after: nil, client: client.client)
            #expect(client.messages == [.timeline(sessionId: "s-1", items: [item("a")], reset: true)])
            await service.ingest(sessionId: "s-1", items: [item("b"), item("a", "grown")], reset: false)
            #expect(client.messages.last == .timeline(sessionId: "s-1", items: [item("b"), item("a", "grown")], reset: false))
            await service.remove(sessionId: "s-1")
        }
    }

    @Test func aFedSessionReadsNoTranscript() async throws {
        try await withService { service in
            await service.ingest(sessionId: "s-1", items: [item("a")], reset: false)
            let client = TimelineRecorder()
            await service.watch(timelineSession(), after: nil, client: client.client)
            await service.tick("s-1")
            #expect(client.batches.map(\.ids) == [["a"]])
            #expect(await service.excerpts(of: timelineSession(), limit: 5) == ["Agent: x"])
            await service.remove(sessionId: "s-1")
        }
    }

    @Test func seedThenIngestKeepsOrder() async throws {
        try await withService { service in
            await service.ingest(sessionId: "s-1", items: [item("stale")], reset: false)
            await service.seed(sessionId: "s-1", history: [item("h1"), item("h2")])
            await service.ingest(sessionId: "s-1", items: [item("live"), item("h1", "edited")], reset: false)
            let client = TimelineRecorder()
            await service.watch(timelineSession(), after: nil, client: client.client)
            #expect(client.batches.map(\.ids) == [["h1", "h2", "live"]])
            #expect(client.messages == [.timeline(sessionId: "s-1", items: [item("h1", "edited"), item("h2"), item("live")], reset: true)])
            await service.remove(sessionId: "s-1")
        }
    }

    @Test func aResetIngestReplacesWhatWatchersHave() async throws {
        try await withService { service in
            let client = TimelineRecorder()
            await service.seed(sessionId: "s-1", history: [item("a")])
            await service.watch(timelineSession(), after: nil, client: client.client)
            await service.ingest(sessionId: "s-1", items: [item("b")], reset: true)
            #expect(client.batches.map(\.ids) == [["a"], ["b"]])
            #expect(client.batches.map(\.reset) == [true, true])
            await service.remove(sessionId: "s-1")
        }
    }

    @Test func unknownAndOversizedItemsAreNotStored() async throws {
        try await withService { service in
            let unknown = TimelineItem(id: "u", at: Self.at, kind: .unknown)
            let huge = item("big", String(repeating: "\"", count: 600 << 10))
            await service.ingest(sessionId: "s-1", items: [unknown, huge, item("a")], reset: false)
            #expect(await service.itemCount("s-1") == 1)
            await service.remove(sessionId: "s-1")
        }
    }

    @Test func aStreamedMessageAtItsCapIsStored() async throws {
        try await withService { service in
            // Quotes encode as two bytes each: the worst a sanitized message can grow to.
            let capped = item("m", String(repeating: "\"", count: LiveTimeline.maxTextBytes))
            await service.ingest(sessionId: "s-1", items: [capped], reset: false)
            #expect(await service.itemCount("s-1") == 1)
            await service.remove(sessionId: "s-1")
        }
    }

    @Test func theStoreStaysBounded() async throws {
        try await withService { service in
            let items = (0..<10_000).map { item("m\($0)") }
            await service.ingest(sessionId: "s-1", items: items, reset: false)
            let count = try #require(await service.itemCount("s-1"))
            #expect(count <= TimelineService.Settings().maxItems)
            await service.remove(sessionId: "s-1")
            #expect(await service.itemCount("s-1") == nil)
        }
    }
}

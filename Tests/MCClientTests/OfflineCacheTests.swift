import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCClient

enum CacheFixtures {
    static let date = Date(timeIntervalSince1970: 1_800_000_000)

    static let session = SessionInfo(
        id: "s-1", name: "atelier-1", projectPath: "/Users/me/code/atelier", status: .working,
        lastActivity: date, task: "Fix the build"
    )

    static func decision(_ n: Int, status: DecisionStatus = .pending) -> DecisionRecord {
        DecisionRecord(
            id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))!, sessionId: "s-1",
            requestId: "r-\(n)", toolName: "Bash", headline: "Run \(n)", detail: "make \(n)", status: status,
            decidedBy: nil, reason: nil, createdAt: date, decidedAt: status == .pending ? nil : date
        )
    }

    static func item(_ id: String, _ text: String = "hello") -> TimelineItem {
        TimelineItem(id: id, at: date, kind: .assistantText(text: text))
    }

    static func timeline(_ session: String, items: [TimelineItem] = [item("a")]) -> CachedTimeline {
        CachedTimeline(sessionId: session, items: items, viewedAt: date)
    }

    static func state(host: String = "me@studio", timelines: [CachedTimeline] = [timeline("s-1")]) -> CachedState {
        CachedState(
            savedAt: date, host: host, sessions: [session], pending: [decision(1)],
            resolved: [decision(2, status: .allowed)], timelines: timelines
        )
    }
}

@Suite struct OfflineCacheTests {
    private func scratchCache() -> (OfflineCache, URL) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("mc-cache-" + UUID().uuidString)
        return (OfflineCache(directory: base.appendingPathComponent("Octopod")), base)
    }

    private func mode(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int) ?? -1
    }

    @Test func roundTripsPrivately() throws {
        let (cache, base) = scratchCache()
        defer { try? FileManager.default.removeItem(at: base) }
        let state = CacheFixtures.state()
        try cache.save(state)
        #expect(cache.load(host: "me@studio") == state)
        #expect(mode(cache.directory) == 0o700)
        #expect(mode(cache.file) == 0o600)
        #expect(state.formatVersion == CachedState.formatVersion)
        // Saving again replaces it.
        try cache.save(CacheFixtures.state(timelines: []))
        #expect(cache.load(host: "me@studio")?.timelines == [])
    }

    @Test func anotherStudiosCacheIsRemovedNotShown() throws {
        let (cache, base) = scratchCache()
        defer { try? FileManager.default.removeItem(at: base) }
        try cache.save(CacheFixtures.state())
        #expect(cache.load(host: "me@laptop") == nil)
        #expect(!FileManager.default.fileExists(atPath: cache.file.path))
        #expect(cache.load(host: "me@studio") == nil)
    }

    @Test(arguments: ["not json", #"{"formatVersion":0}"#])
    func anUnreadableOrOlderFileIsRemoved(_ content: String) throws {
        let (cache, base) = scratchCache()
        defer { try? FileManager.default.removeItem(at: base) }
        try cache.save(CacheFixtures.state())
        var json = content
        if content.contains("formatVersion") {
            json = String(decoding: try Data(contentsOf: cache.file), as: UTF8.self)
                .replacingOccurrences(of: #""formatVersion":1"#, with: #""formatVersion":0"#)
        }
        try Data(json.utf8).write(to: cache.file)
        #expect(cache.load(host: "me@studio") == nil)
        #expect(!FileManager.default.fileExists(atPath: cache.file.path))
    }

    @Test func anOversizedFileIsNeverRead() throws {
        let (cache, base) = scratchCache()
        defer { try? FileManager.default.removeItem(at: base) }
        try cache.save(CacheFixtures.state())
        let handle = try FileHandle(forWritingTo: cache.file)
        try handle.truncate(atOffset: UInt64(OfflineCache.maxBytes + 1))
        try handle.close()
        #expect(cache.load(host: "me@studio") == nil)
        #expect(!FileManager.default.fileExists(atPath: cache.file.path))
    }

    @Test func shrinksToFitTimelinesFirstThenResolved() throws {
        let big = String(repeating: "x", count: 4000)
        let state = CacheFixtures.state(timelines: [
            CacheFixtures.timeline("new", items: [CacheFixtures.item("1", big)]),
            CacheFixtures.timeline("old", items: [CacheFixtures.item("2", big)]),
        ])
        let full = try #require(OfflineCache.encode(state))
        let oneTimeline = try #require(OfflineCache.encode(state, limit: full.count - 1000))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode(CachedState.self, from: oneTimeline).timelines.map(\.sessionId) == ["new"])
        let bare = state.with(resolved: [], timelines: [])
        let bareSize = try #require(OfflineCache.encode(bare)).count
        let shrunk = try #require(OfflineCache.encode(state, limit: bareSize))
        #expect(try decoder.decode(CachedState.self, from: shrunk) == bare)
        #expect(OfflineCache.encode(state, limit: 10) == nil)
    }

    @Test func aStateThatCannotFitRemovesTheOldCache() throws {
        let (cache, base) = scratchCache()
        defer { try? FileManager.default.removeItem(at: base) }
        try cache.save(CacheFixtures.state())
        try cache.save(CacheFixtures.state(), limit: 10)
        #expect(!FileManager.default.fileExists(atPath: cache.file.path))
    }

    @Test func theStandardPlaceIsTheUsersCaches() {
        #expect(OfflineCache.standard(home: "/Users/me").file.path
            == "/Users/me/Library/Caches/Octopod/offline-state.json")
        #expect(OfflineCache.maxBytes == 20 * 1024 * 1024)
    }

    @Test func theStoreSerializesAndRemembersFailures() async throws {
        let (cache, base) = scratchCache()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = OfflineCacheStore(cache: cache)
        await store.save(CacheFixtures.state())
        #expect(await store.lastError == nil)
        #expect(await store.load(host: "me@studio") == CacheFixtures.state())
        await store.clear()
        #expect(await store.load(host: "me@studio") == nil)

        // A file where the directory should be: saving fails, and says so.
        try FileManager.default.removeItem(at: cache.directory)
        FileManager.default.createFile(atPath: cache.directory.path, contents: Data())
        await store.save(CacheFixtures.state())
        #expect(await store.lastError != nil)
        #expect(store.cache.directory == cache.directory)
    }
}

@Suite struct TimelineRecorderTests {
    private let date = CacheFixtures.date

    @Test func recordsResetsAppendsAndReplacesItems() {
        var recorder = TimelineRecorder()
        recorder = recorder.applying(.timeline(sessionId: "s-1", items: [CacheFixtures.item("a"), CacheFixtures.item("b")], reset: true), at: date)
        recorder = recorder.applying(.timeline(sessionId: "s-1", items: [CacheFixtures.item("b", "edited"), CacheFixtures.item("c")], reset: false), at: date)
        #expect(recorder.timelines.map(\.sessionId) == ["s-1"])
        #expect(recorder.timelines[0].items == [CacheFixtures.item("a"), CacheFixtures.item("b", "edited"), CacheFixtures.item("c")])
        recorder = recorder.applying(.timeline(sessionId: "s-1", items: [CacheFixtures.item("z")], reset: true), at: date)
        #expect(recorder.timelines[0].items == [CacheFixtures.item("z")])
        // Appending to a session never seen starts it.
        recorder = recorder.applying(.timeline(sessionId: "s-2", items: [CacheFixtures.item("q")], reset: false), at: date)
        #expect(recorder.timelines.map(\.sessionId) == ["s-2", "s-1"])
        #expect(recorder.applying(.projects([]), at: date) == recorder)
    }

    @Test func keepsTheLastTenViewedSessionsAndTheNewestItems() {
        var recorder = TimelineRecorder()
        for n in 0..<12 {
            recorder = recorder.applying(.timeline(sessionId: "s-\(n)", items: [CacheFixtures.item("i")], reset: true), at: date)
        }
        #expect(recorder.timelines.count == TimelineRecorder.capacity)
        #expect(recorder.timelines.first?.sessionId == "s-11")
        #expect(recorder.timelines.last?.sessionId == "s-2")
        let many = (0..<(TimelineRecorder.maxItems + 5)).map { CacheFixtures.item("\($0)") }
        recorder = recorder.applying(.timeline(sessionId: "big", items: many, reset: true), at: date)
        #expect(recorder.timelines[0].items.count == TimelineRecorder.maxItems)
        #expect(recorder.timelines[0].items.first?.id == "5")
    }

    /// FEEL2: the laptop records every streamed piece in place. It records what `applying`
    /// does, and a duplicate id kept from an older file is replaced at its first place.
    @Test func recordingInPlaceMatchesApplying() {
        var inPlace = TimelineRecorder(timelines: [
            CachedTimeline(sessionId: "s-1", items: [CacheFixtures.item("a"), CacheFixtures.item("a", "twin")], viewedAt: date),
            CachedTimeline(sessionId: "s-2", items: [CacheFixtures.item("q")], viewedAt: date),
        ])
        let message = ServerMessage.timeline(
            sessionId: "s-1", items: [CacheFixtures.item("a", "edited"), CacheFixtures.item("b"), CacheFixtures.item("b", "again")],
            reset: false)
        let applied = inPlace.applying(message, at: date)
        inPlace.apply(message, at: date)
        #expect(inPlace == applied)
        #expect(inPlace.timelines.map(\.sessionId) == ["s-1", "s-2"])
        #expect(inPlace.timelines[0].items == [
            CacheFixtures.item("a", "edited"), CacheFixtures.item("a", "twin"), CacheFixtures.item("b", "again"),
        ])
        inPlace.apply(.projects([]), at: date)
        #expect(inPlace == applied)
    }
}

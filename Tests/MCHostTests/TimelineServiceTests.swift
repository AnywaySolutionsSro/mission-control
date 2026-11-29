import Foundation
import Synchronization
import MCProtocol
import Testing
@testable import MCHost

private func withService(
    settings: TimelineService.Settings = TimelineService.Settings(),
    locate: URL?? = nil,
    log: @escaping @Sendable (String) -> Void = { _ in },
    _ body: (TranscriptDir, TimelineService) async throws -> Void
) async throws {
    let dir = try TranscriptDir()
    defer { dir.cleanup() }
    try await body(dir, manualService(dir, settings: settings, locate: locate, log: log))
}

private func lines(_ range: Range<Int>, prefix: String = "m") -> String {
    range.map { "\(prefix)\($0) t\($0)\n" }.joined()
}

@Suite struct TimelineServiceTests {
    private let session = timelineSession()

    @Test func aWatchGetsEverythingThenWhatIsNew() async throws {
        try await withService { dir, service in
            try dir.append("a hi\nb there\n")
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            #expect(client.batches.map(\.ids) == [["a", "b"]])
            #expect(client.batches.map(\.reset) == [true])
            #expect(await service.isTailing("s-1"))
            try dir.append("c more\nb replaced\n")
            await service.tick("s-1")
            #expect(client.batches.last?.ids == ["c", "b"])
            #expect(client.batches.last?.reset == false)
            #expect(client.texts == ["hi#1", "there#2", "more#3", "replaced#4"])
            // Nothing new, nothing sent.
            await service.tick("s-1")
            #expect(client.messages.count == 2)
        }
    }

    @Test func aMissingTranscriptAnswersAnEmptyResetThenFollowsTheFile() async throws {
        try await withService { dir, service in
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            #expect(client.messages == [.timeline(sessionId: "s-1", items: [], reset: true)])
            try dir.append("a late\n")
            await service.tick("s-1")
            #expect(client.batches.last?.ids == ["a"])
        }
    }

    @Test func aSessionWithoutATranscriptPathServesNothing() async throws {
        try await withService(locate: .some(nil)) { _, service in
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await service.tick("s-1")
            #expect(client.messages == [.timeline(sessionId: "s-1", items: [], reset: true)])
        }
    }

    @Test func watchingAfterAKnownItemSendsOnlyLaterChanges() async throws {
        try await withService { dir, service in
            try dir.append("a 1\nb 2\nc 3\n")
            let first = TimelineRecorder()
            await service.watch(session, after: nil, client: first.client)
            let upToDate = TimelineRecorder()
            await service.watch(session, after: "c", client: upToDate.client)
            #expect(upToDate.messages.isEmpty)
            try dir.append("a 1-done\n")
            let fromB = TimelineRecorder()
            await service.watch(session, after: "b", client: fromB.client)
            #expect(fromB.batches.map(\.ids) == [["a", "c"]])
            #expect(fromB.batches.map(\.reset) == [false])
            // The anchor itself changed since it was first stored, so it comes again too.
            let fromA = TimelineRecorder()
            await service.watch(session, after: "a", client: fromA.client)
            #expect(fromA.batches.map(\.ids) == [["a", "b", "c"]])
            let unknown = TimelineRecorder()
            await service.watch(session, after: "zz", client: unknown.client)
            #expect(unknown.batches.map(\.ids) == [["a", "b", "c"]])
            #expect(unknown.batches.map(\.reset) == [true])
            // The first watcher hears of the replacement on the next push.
            await service.tick("s-1")
            #expect(first.batches.last?.ids == ["a"])
            #expect(await service.watcherCount("s-1") == 5)
        }
    }

    @Test func truncationResetsEveryWatcherWithAFreshParser() async throws {
        try await withService { dir, service in
            try dir.append("a 1\nb 2\n")
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            try Data("x new\n".utf8).write(to: dir.transcript)
            await service.tick("s-1")
            #expect(client.batches.last?.ids == ["x"])
            #expect(client.batches.last?.reset == true)
            #expect(client.texts.last == "new#1")
            #expect(await service.itemCount("s-1") == 1)
        }
    }

    @Test func aRefusedTranscriptIsLoggedOnce() async throws {
        let logs = LogRecorder()
        try await withService(log: logs.record) { dir, service in
            let target = dir.base.appendingPathComponent("elsewhere.jsonl")
            try dir.append("a 1\n", to: target)
            try FileManager.default.createSymbolicLink(at: dir.transcript, withDestinationURL: target)
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await service.tick("s-1")
            #expect(logs.all.filter { $0.contains("refused") }.count == 1)
            try FileManager.default.removeItem(at: dir.transcript)
            await service.tick("s-1")
            try FileManager.default.createSymbolicLink(at: dir.transcript, withDestinationURL: target)
            await service.tick("s-1")
            #expect(logs.all.filter { $0.contains("refused") }.count == 2)
            #expect(client.messages == [.timeline(sessionId: "s-1", items: [], reset: true)])
        }
    }

    @Test func pushesAreBatchedByCount() async throws {
        // A byte budget of one message per tick, to see the count limit on its own.
        var settings = TimelineService.Settings()
        settings.maxBytesPerTick = 1
        try await withService(settings: settings) { dir, service in
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            try dir.append(lines(0..<600))
            await service.tick("s-1")
            await service.tick("s-1")
            #expect(client.batches.dropFirst().map(\.ids.count) == [256, 256])
            await service.tick("s-1")
            await service.tick("s-1")
            #expect(client.batches.dropFirst().map(\.ids.count) == [256, 256, 88])
            #expect(client.batches.dropFirst().allSatisfy { !$0.reset })
            #expect(client.batches.dropFirst().flatMap(\.ids) == (0..<600).map { "m\($0)" })
        }
    }

    @Test func theAnswerToAWatchIsPacedOneMessagePerTick() async throws {
        var settings = TimelineService.Settings()
        settings.maxBytesPerTick = 1
        try await withService(settings: settings) { dir, service in
            try dir.append(lines(0..<600))
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            // A large store never floods the client's buffer at once (R2 M-4).
            #expect(client.batches.map(\.ids.count) == [256])
            await service.tick("s-1")
            try dir.append("late 1\n")
            await service.tick("s-1")
            // What arrives meanwhile queues behind the rest of the answer.
            #expect(client.batches.map(\.ids.count) == [256, 256, 89])
            #expect(client.batches.map(\.reset) == [true, false, false])
            #expect(client.batches.flatMap(\.ids) == (0..<600).map { "m\($0)" } + ["late"])
        }
    }

    @Test func aResetOwedToAWatcherIsPacedToo() async throws {
        var settings = TimelineService.Settings()
        settings.maxItemsPerMessage = 2
        try await withService(settings: settings) { dir, service in
            try dir.append(lines(0..<3))
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await service.tick("s-1")
            let next = dir.project.appendingPathComponent(UUID().uuidString.lowercased() + ".jsonl")
            try dir.append(lines(0..<3), to: next)
            #expect(await service.move(session, to: next.path))
            await service.tick("s-1")
            #expect(client.batches.last?.ids.count == 2)
            #expect(client.batches.last?.reset == true)
            await service.tick("s-1")
            #expect(client.batches.last?.ids == ["m2"])
            #expect(client.batches.last?.reset == false)
        }
    }

    @Test func aClientThatCannotTakeItsResetLosesTheWatch() async throws {
        try await withService { dir, service in
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            let next = dir.project.appendingPathComponent(UUID().uuidString.lowercased() + ".jsonl")
            try dir.append("x 1\n", to: next)
            #expect(await service.move(session, to: next.path))
            client.refuse()
            await service.tick("s-1")
            #expect(await service.watcherCount("s-1") == 0)
        }
    }

    @Test func aMoveToTheTranscriptAlreadyReadChangesNothing() async throws {
        try await withService { dir, service in
            try dir.append("a 1\n")
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            // A compaction reports the same transcript again: no reset, no re-read (R2 M-3).
            #expect(await service.move(session, to: dir.transcript.path))
            await service.tick("s-1")
            #expect(client.batches.map(\.reset) == [true])
        }
    }

    @Test func pushesAreBatchedByBytesAndOversizedItemsDropped() async throws {
        var settings = TimelineService.Settings()
        settings.maxMessageBytes = 200
        settings.maxItemBytes = 200
        let logs = LogRecorder()
        try await withService(settings: settings, log: logs.record) { dir, service in
            try dir.append("a 1\nb 2\nc 3\nbig BIG\nu UNKNOWN\nn NONE\n")
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await service.tick("s-1")
            #expect(client.batches.map(\.ids) == [["a", "b"], ["c"]])
            #expect(logs.all.contains { $0.contains("dropped item big") })
        }
    }

    /// A message is one line, and a started line cannot be overtaken by an approval: the
    /// default keeps messages at 64 KiB. An item above that is kept and travels alone.
    @Test func anItemLargerThanAMessageTravelsAlone() async throws {
        #expect(TimelineService.Settings().maxMessageBytes == 32 * 1_024)
        #expect(TimelineService.Settings().maxItemBytes == 768 * 1_024)
        var settings = TimelineService.Settings()
        settings.maxMessageBytes = 200
        settings.maxItemBytes = 400_000
        let logs = LogRecorder()
        try await withService(settings: settings, log: logs.record) { dir, service in
            try dir.append("a 1\nbig BIG\nc 3\n")
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await service.tick("s-1")
            await service.tick("s-1")
            #expect(client.batches.map(\.ids) == [["a"], ["big"], ["c"]])
            #expect(!logs.all.contains { $0.contains("dropped") })
        }
    }

    /// Review round 2, N5: small messages must not make history slower. A tick sends as
    /// many messages as its byte budget allows: with the defaults that is 256 KiB a tick,
    /// what one message carried before (2.5 MiB/s at the 100 ms interval).
    @Test func aTickSendsSeveralSmallMessagesUpToItsByteBudget() async throws {
        #expect(TimelineService.Settings().maxBytesPerTick == 256 * 1_024)
        #expect(TimelineService.Settings().maxBytesPerTick / TimelineService.Settings().maxMessageBytes == 8)
        var settings = TimelineService.Settings()
        settings.maxMessageBytes = 150
        settings.maxBytesPerTick = 600
        try await withService(settings: settings) { dir, service in
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            try dir.append(lines(0..<40))
            await service.tick("s-1")
            let first = client.batches.dropFirst()
            // Several messages in one tick, each within its own limit, about the budget in all.
            #expect(first.count >= 4)
            let sent = first.flatMap(\.ids)
            #expect(sent == (0..<sent.count).map { "m\($0)" })
            #expect(sent.count < 40)
            // The rest follows on later ticks, in order and without repeats.
            for _ in 1...20 { await service.tick("s-1") }
            #expect(client.batches.flatMap(\.ids) == (0..<40).map { "m\($0)" })
        }
    }

    /// N5, the other half: a client whose link is behind says how much room it has, and
    /// the timeline sends no more than that, so history is paced by the link instead of
    /// overflowing the client's queue.
    @Test func aClientWithoutRoomIsSentNothingUntilItHasSome() async throws {
        var settings = TimelineService.Settings()
        settings.maxMessageBytes = 150
        try await withService(settings: settings) { dir, service in
            let recorder = TimelineRecorder()
            let room = Mutex(0)
            let client = TimelineClient(id: recorder.id, room: { room.withLock { $0 } }, deliver: recorder.client.deliver)
            await service.watch(session, after: nil, client: client)
            try dir.append(lines(0..<40))
            await service.tick("s-1")
            await service.tick("s-1")
            #expect(recorder.batches.count == 1)
            room.withLock { $0 = 2 }
            await service.tick("s-1")
            #expect(recorder.batches.count == 3)
            room.withLock { $0 = .max }
            for _ in 1...20 { await service.tick("s-1") }
            #expect(recorder.batches.flatMap(\.ids) == (0..<40).map { "m\($0)" })
        }
    }

    @Test func aWatcherThatFallsTooFarBehindIsReset() async throws {
        var settings = TimelineService.Settings()
        settings.maxItems = 10
        try await withService(settings: settings) { dir, service in
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            try dir.append(lines(0..<30))
            await service.tick("s-1")
            #expect(client.batches.last?.reset == true)
            #expect(client.batches.last?.ids == (20..<30).map { "m\($0)" })
        }
    }

    @Test func pendingItemsThatWereDroppedAreSkipped() async throws {
        var settings = TimelineService.Settings()
        settings.maxItems = 5
        try await withService(settings: settings) { dir, service in
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            try dir.append(lines(0..<5))
            await service.tick("s-1")
            // m0 is queued again, then dropped as the oldest when m5 arrives.
            try dir.append("m0 again\nm5 t5\n")
            await service.tick("s-1")
            #expect(client.batches.dropFirst().map(\.ids) == [(0..<5).map { "m\($0)" }, ["m5"]])
            await service.tick("s-1")
            #expect(client.messages.count == 3)
        }
    }

    @Test func unwatchingStopsTailingButKeepsTheStore() async throws {
        try await withService { dir, service in
            try dir.append("a 1\n")
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await service.unwatch(sessionId: "s-1", clientId: client.id)
            #expect(await service.isTailing("s-1") == false)
            #expect(await service.watcherCount("s-1") == 0)
            #expect(await service.itemCount("s-1") == 1)
            try dir.append("b 2\n")
            await service.tick("s-1")
            #expect(client.messages.count == 1)
            let again = TimelineRecorder()
            await service.watch(session, after: "a", client: again.client)
            #expect(again.batches.map(\.ids) == [["b"]])
            #expect(again.texts == ["2#2"])
            await service.unwatch(sessionId: "nope", clientId: client.id)
        }
    }

    @Test func aGoneClientLosesEveryWatch() async throws {
        try await withService { dir, service in
            let client = TimelineRecorder()
            let other = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await service.watch(timelineSession("s-2"), after: nil, client: client.client)
            await service.watch(session, after: nil, client: other.client)
            await service.clientGone(client.id)
            #expect(await service.watcherCount("s-1") == 1)
            #expect(await service.watcherCount("s-2") == 0)
            #expect(await service.isTailing("s-1"))
            #expect(await service.isTailing("s-2") == false)
        }
    }

    @Test func aClientThatCannotTakeMoreLosesEveryWatch() async throws {
        try await withService { dir, service in
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await service.watch(timelineSession("s-2"), after: nil, client: client.client)
            client.refuse()
            try dir.append("a 1\n")
            await service.tick("s-1")
            #expect(await service.watcherCount("s-1") == 0)
            #expect(await service.watcherCount("s-2") == 0)
            let refusing = TimelineRecorder()
            refusing.refuse()
            await service.watch(session, after: nil, client: refusing.client)
            #expect(await service.watcherCount("s-1") == 0)
        }
    }

    @Test func aRemovedSessionSendsNothingMore() async throws {
        try await withService { dir, service in
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await service.remove(sessionId: "s-1")
            try dir.append("a 1\n")
            await service.tick("s-1")
            #expect(client.messages.count == 1)
            #expect(await service.itemCount("s-1") == nil)
            #expect(await service.isTailing("s-1") == false)
            #expect(await service.watcherCount("s-1") == 0)
        }
    }

    @Test func aMovedTranscriptResetsWatchers() async throws {
        try await withService { dir, service in
            try dir.append("a old\n")
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            let next = dir.project.appendingPathComponent(UUID().uuidString.lowercased() + ".jsonl")
            try dir.append("x cleared\n", to: next)
            #expect(await service.move(session, to: next.path))
            await service.tick("s-1")
            #expect(client.batches.last?.ids == ["x"])
            #expect(client.batches.last?.reset == true)
            // A move before any watch is kept for the first watch.
            #expect(await service.move(timelineSession("s-2"), to: next.path))
            let later = TimelineRecorder()
            await service.watch(timelineSession("s-2"), after: nil, client: later.client)
            #expect(later.batches.map(\.ids) == [["x"]])
        }
    }

    @Test func theLoopReadsAndPushesOnItsOwn() async throws {
        let dir = try TranscriptDir()
        defer { dir.cleanup() }
        var settings = TimelineService.Settings()
        settings.interval = .milliseconds(5)
        let service = TimelineService(
            roots: [.claude: dir.root], locate: { _ in dir.transcript }, makeParser: { _ in FakeParser() }, settings: settings,
            log: { _ in })
        let client = TimelineRecorder()
        await service.watch(session, after: nil, client: client.client)
        try dir.append("a 1\n")
        #expect(await eventually { client.batches.count == 2 })
        await service.unwatch(sessionId: "s-1", clientId: client.id)
        #expect(await service.isTailing("s-1") == false)
    }

    @Test func claudeSessionsAreFoundByThePathRule() async throws {
        let dir = try TranscriptDir()
        defer { dir.cleanup() }
        let home = dir.base.path
        let service = TimelineService.agents(home: home, makeParser: { _ in FakeParser() }, log: { _ in })
        #expect(service.roots[.claude]?.path == home + "/.claude/projects")
        #expect(service.roots[.codex]?.path == home + "/.codex/sessions")
        let cwd = dir.base.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased()
        let transcript = try #require(ClaudeTranscriptPath.resolve(cwd: cwd.path, sessionId: id, home: home))
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try dir.append("a found\n", to: transcript)
        let session = SessionInfo(id: id, name: "mc", projectPath: cwd.path, status: .working, lastActivity: Date(), task: nil)
        let client = TimelineRecorder()
        await service.watch(session, after: nil, client: client.client)
        #expect(client.texts == ["found#1"])
        await service.remove(sessionId: id)
    }
}

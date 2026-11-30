import Foundation
import Synchronization
import MCProtocol
import Testing
@testable import MCHost

private func withService(
    settings: TimelineService.Settings = TimelineService.Settings(),
    log: @escaping @Sendable (String) -> Void = { _ in },
    _ body: (TimelineFeed, TimelineService) async throws -> Void
) async throws {
    let service = manualService(settings: settings, log: log)
    try await body(TimelineFeed(service), service)
}

private func lines(_ range: Range<Int>, prefix: String = "m") -> String {
    range.map { "\(prefix)\($0) t\($0)\n" }.joined()
}

@Suite struct TimelineServiceTests {
    private let session = timelineSession()

    @Test func aWatchGetsEverythingThenWhatIsNew() async throws {
        try await withService { feed, service in
            await feed.append("a hi\nb there\n")
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            #expect(client.batches.map(\.ids) == [["a", "b"]])
            #expect(client.batches.map(\.reset) == [true])
            #expect(await service.hasPushLoop("s-1"))
            await feed.append("c more\nb replaced\n")
            await service.tick("s-1")
            #expect(client.batches.last?.ids == ["c", "b"])
            #expect(client.batches.last?.reset == false)
            #expect(client.texts == ["hi#1", "there#2", "more#3", "replaced#4"])
            // Nothing new, nothing sent.
            await service.tick("s-1")
            #expect(client.messages.count == 2)
        }
    }

    @Test func anEmptyTimelineAnswersAnEmptyResetThenFollowsWhatIsFed() async throws {
        try await withService { feed, service in
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            #expect(client.messages == [.timeline(sessionId: "s-1", items: [], reset: true)])
            await feed.append("a late\n")
            await service.tick("s-1")
            #expect(client.batches.last?.ids == ["a"])
        }
    }

    @Test func watchingAfterAKnownItemSendsOnlyLaterChanges() async throws {
        try await withService { feed, service in
            await feed.append("a 1\nb 2\nc 3\n")
            let first = TimelineRecorder()
            await service.watch(session, after: nil, client: first.client)
            let upToDate = TimelineRecorder()
            await service.watch(session, after: "c", client: upToDate.client)
            #expect(upToDate.messages.isEmpty)
            await feed.append("a 1-done\n")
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

    @Test func aResetFeedResetsEveryWatcher() async throws {
        try await withService { feed, service in
            await feed.append("a 1\nb 2\n")
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await feed.append("x new\n", reset: true)
            await service.tick("s-1")
            #expect(client.batches.last?.ids == ["x"])
            #expect(client.batches.last?.reset == true)
            #expect(client.texts.last == "new#3")
            #expect(await service.itemCount("s-1") == 1)
        }
    }

    @Test func pushesAreBatchedByCount() async throws {
        // A byte budget of one message per tick, to see the count limit on its own.
        var settings = TimelineService.Settings()
        settings.maxBytesPerTick = 1
        try await withService(settings: settings) { feed, service in
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await feed.append(lines(0..<600))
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
        try await withService(settings: settings) { feed, service in
            await feed.append(lines(0..<600))
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            // A large store never floods the client's buffer at once (R2 M-4).
            #expect(client.batches.map(\.ids.count) == [256])
            await service.tick("s-1")
            await feed.append("late 1\n")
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
        try await withService(settings: settings) { feed, service in
            await feed.append(lines(0..<3))
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await service.tick("s-1")
            await feed.append(lines(0..<3), reset: true)
            await service.tick("s-1")
            #expect(client.batches.last?.ids.count == 2)
            #expect(client.batches.last?.reset == true)
            await service.tick("s-1")
            #expect(client.batches.last?.ids == ["m2"])
            #expect(client.batches.last?.reset == false)
        }
    }

    @Test func aClientThatCannotTakeItsResetLosesTheWatch() async throws {
        try await withService { feed, service in
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await feed.append("x 1\n", reset: true)
            client.refuse()
            await service.tick("s-1")
            #expect(await service.watcherCount("s-1") == 0)
        }
    }

    @Test func pushesAreBatchedByBytesAndOversizedItemsDropped() async throws {
        var settings = TimelineService.Settings()
        settings.maxMessageBytes = 200
        settings.maxItemBytes = 200
        let logs = LogRecorder()
        try await withService(settings: settings, log: logs.record) { feed, service in
            await feed.append("a 1\nb 2\nc 3\nbig BIG\nu UNKNOWN\nn NONE\n")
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
        try await withService(settings: settings, log: logs.record) { feed, service in
            await feed.append("a 1\nbig BIG\nc 3\n")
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
        try await withService(settings: settings) { feed, service in
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await feed.append(lines(0..<40))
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
        try await withService(settings: settings) { feed, service in
            let recorder = TimelineRecorder()
            let room = Mutex(0)
            let client = TimelineClient(id: recorder.id, room: { room.withLock { $0 } }, deliver: recorder.client.deliver)
            await service.watch(session, after: nil, client: client)
            await feed.append(lines(0..<40))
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
        try await withService(settings: settings) { feed, service in
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await feed.append(lines(0..<30))
            await service.tick("s-1")
            #expect(client.batches.last?.reset == true)
            #expect(client.batches.last?.ids == (20..<30).map { "m\($0)" })
        }
    }

    @Test func pendingItemsThatWereDroppedAreSkipped() async throws {
        var settings = TimelineService.Settings()
        settings.maxItems = 5
        try await withService(settings: settings) { feed, service in
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await feed.append(lines(0..<5))
            await service.tick("s-1")
            // m0 is queued again, then dropped as the oldest when m5 arrives.
            await feed.append("m0 again\nm5 t5\n")
            await service.tick("s-1")
            #expect(client.batches.dropFirst().map(\.ids) == [(0..<5).map { "m\($0)" }, ["m5"]])
            await service.tick("s-1")
            #expect(client.messages.count == 3)
        }
    }

    @Test func unwatchingStopsPushingButKeepsTheStore() async throws {
        try await withService { feed, service in
            await feed.append("a 1\n")
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await service.unwatch(sessionId: "s-1", clientId: client.id)
            #expect(await service.hasPushLoop("s-1") == false)
            #expect(await service.watcherCount("s-1") == 0)
            #expect(await service.itemCount("s-1") == 1)
            await feed.append("b 2\n")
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
        try await withService { feed, service in
            let client = TimelineRecorder()
            let other = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await service.watch(timelineSession("s-2"), after: nil, client: client.client)
            await service.watch(session, after: nil, client: other.client)
            await service.clientGone(client.id)
            #expect(await service.watcherCount("s-1") == 1)
            #expect(await service.watcherCount("s-2") == 0)
            #expect(await service.hasPushLoop("s-1"))
            #expect(await service.hasPushLoop("s-2") == false)
        }
    }

    @Test func aClientThatCannotTakeMoreLosesEveryWatch() async throws {
        try await withService { feed, service in
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await service.watch(timelineSession("s-2"), after: nil, client: client.client)
            client.refuse()
            await feed.append("a 1\n")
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
        try await withService { feed, service in
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            await service.remove(sessionId: "s-1")
            #expect(await service.itemCount("s-1") == nil)
            #expect(await service.hasPushLoop("s-1") == false)
            #expect(await service.watcherCount("s-1") == 0)
            // A late event of its agent starts a new store nobody watches.
            await feed.append("a 1\n")
            await service.tick("s-1")
            #expect(client.messages.count == 1)
        }
    }

    @Test func theLoopPushesOnItsOwn() async throws {
        var settings = TimelineService.Settings()
        settings.interval = .milliseconds(5)
        let service = TimelineService(settings: settings, log: { _ in })
        let client = TimelineRecorder()
        await service.watch(session, after: nil, client: client.client)
        await TimelineFeed(service).append("a 1\n")
        #expect(await eventually { client.batches.count == 2 })
        await service.unwatch(sessionId: "s-1", clientId: client.id)
        #expect(await service.hasPushLoop("s-1") == false)
    }
}

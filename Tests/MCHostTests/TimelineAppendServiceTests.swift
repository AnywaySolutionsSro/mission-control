import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A client that reads appends, with a backlog the test sets.
private final class AppendingClient: Sendable {
    private let state = Mutex<(messages: [ServerMessage], backlog: Int, room: Int, accepting: Bool)>(([], 0, .max, true))
    let id = UUID()
    let pacing: TimelineClient.Pacing
    let appends: Bool

    init(pacing: TimelineClient.Pacing = .adaptive, appends: Bool = true) {
        self.pacing = pacing
        self.appends = appends
    }

    var client: TimelineClient {
        TimelineClient(
            id: id, room: { [self] in state.withLock { $0.room } }, backlog: { [self] in state.withLock { $0.backlog } },
            pacing: pacing, appends: appends
        ) { [self] message in
            state.withLock { state in
                guard state.accepting else { return false }
                state.messages.append(message)
                return true
            }
        }
    }

    var messages: [ServerMessage] { state.withLock { $0.messages } }
    func set(backlog: Int) { state.withLock { $0.backlog = backlog } }
    func set(room: Int) { state.withLock { $0.room = room } }
    func refuse() { state.withLock { $0.accepting = false } }
}

private final class StepClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { instant.withLock { $0 } }
    func advance(_ duration: Duration) { instant.withLock { $0 += duration } }
}

/// N2, spec §8a.7 and R25: per watcher, a growing message goes as appends; everything else
/// whole; each watcher at its own pace.
@Suite(.timeLimit(.minutes(1))) struct TimelineAppendServiceTests {
    private static let at = Date(timeIntervalSince1970: 1_800_000_000)

    private func text(_ id: String, _ text: String) -> TimelineItem {
        TimelineItem(id: id, at: Self.at, kind: .assistantText(text: text))
    }

    private func withService(_ body: (TimelineService, StepClock) async throws -> Void) async throws {
        let clock = StepClock()
        let service = TimelineService(
            sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }, now: { clock.now }, log: { _ in })
        try await body(service, clock)
        await service.remove(sessionId: "s-1")
    }

    /// Ingests `items` once the watcher's pace allowed it.
    private func ingest(_ items: [TimelineItem], _ service: TimelineService, _ clock: StepClock, wait: Duration = .milliseconds(50)) async {
        clock.advance(wait)
        await service.ingest(sessionId: "s-1", items: items, reset: false)
    }

    @Test func aGrowingMessageGoesAsAppendsAfterItsFirstWholeCopy() async throws {
        try await withService { service, clock in
            let client = AppendingClient()
            await service.watch(timelineSession(), after: nil, client: client.client)
            await ingest([text("m", "He")], service, clock)
            await ingest([text("m", "Hello"), text("n", "next")], service, clock)
            await ingest([text("m", "Hello, café")], service, clock)
            #expect(client.messages == [
                .timeline(sessionId: "s-1", items: [], reset: true),
                .timeline(sessionId: "s-1", items: [text("m", "He")], reset: false),
                .timelineAppend(sessionId: "s-1", itemId: "m", offset: 2, text: "llo"),
                .timeline(sessionId: "s-1", items: [text("n", "next")], reset: false),
                // `n` came after it: `m` has finished, and goes whole once (the review's ruling).
                .timeline(sessionId: "s-1", items: [text("m", "Hello, café")], reset: false),
            ])
        }
    }

    @Test func anAnswerThatStopsGrowingGoesWholeOnceAndThenAsAppendsAgain() async throws {
        try await withService { service, clock in
            let client = AppendingClient()
            await service.watch(timelineSession(), after: nil, client: client.client)
            await ingest([text("m", "He")], service, clock)
            await ingest([text("m", "Hello")], service, clock)
            clock.advance(Watcher.finishQuiet - .milliseconds(1))
            await service.tick("s-1")
            #expect(client.messages.count == 3)
            clock.advance(.milliseconds(1))
            await service.tick("s-1")
            #expect(client.messages.last == .timeline(sessionId: "s-1", items: [text("m", "Hello")], reset: false))
            await service.tick("s-1")
            #expect(client.messages.count == 4)
            // It grows again: appends again.
            await ingest([text("m", "Hello!")], service, clock)
            #expect(client.messages.last == .timelineAppend(sessionId: "s-1", itemId: "m", offset: 5, text: "!"))
        }
    }

    @Test func aMessageThatChangedOtherwiseGoesWhole() async throws {
        try await withService { service, clock in
            let client = AppendingClient()
            await service.ingest(sessionId: "s-1", items: [text("m", "Hello")], reset: false)
            // The watch's answer counts as holding the text.
            await service.watch(timelineSession(), after: nil, client: client.client)
            await ingest([text("m", "Help")], service, clock)
            await ingest([text("m", "Help!")], service, clock)
            let later = TimelineItem(id: "m", at: Self.at.addingTimeInterval(1), kind: .assistantText(text: "Help!!"))
            await ingest([later], service, clock)
            // Text unchanged: nothing goes.
            await ingest([later], service, clock)
            #expect(client.messages == [
                .timeline(sessionId: "s-1", items: [text("m", "Hello")], reset: true),
                .timeline(sessionId: "s-1", items: [text("m", "Help")], reset: false),
                .timelineAppend(sessionId: "s-1", itemId: "m", offset: 4, text: "!"),
                .timeline(sessionId: "s-1", items: [later], reset: false),
            ])
        }
    }

    @Test func aLongTailGoesInPiecesWithinTheClientsRoom() async throws {
        try await withService { service, clock in
            let client = AppendingClient()
            await service.watch(timelineSession(), after: nil, client: client.client)
            await ingest([text("m", "é")], service, clock)
            let long = "é" + String(repeating: "ü", count: TimelineService.appendBytes)  // two bytes each
            client.set(room: 1)
            await ingest([text("m", long)], service, clock)
            client.set(room: .max)
            await ingest([text("m", long)], service, clock)
            let appends = client.messages.compactMap { message -> (Int, String)? in
                guard case .timelineAppend(_, _, let offset, let text) = message else { return nil }
                return (offset, text)
            }
            #expect(appends.map(\.0) == [1, 1 + TimelineService.appendBytes / 2])
            #expect(appends.allSatisfy { $0.1.utf8.count <= TimelineService.appendBytes })
            #expect("é" + appends.map(\.1).joined() == long)
        }
    }

    @Test func aFullClientIsPacedByItsBacklog() async throws {
        try await withService { service, clock in
            let client = AppendingClient()
            await service.watch(timelineSession(), after: nil, client: client.client)
            client.set(backlog: 9)
            await ingest([text("m", "a")], service, clock, wait: .milliseconds(100))
            #expect(client.messages.count == 1)
            clock.advance(.milliseconds(150))
            await service.pushDue("s-1")
            #expect(client.messages.count == 2)
            client.set(backlog: 0)
            await ingest([text("m", "ab")], service, clock)
            #expect(client.messages.count == 3)
        }
    }

    @Test func anAdaptiveClientThatCannotSayItsBacklogIsPacedAsOneWithNoneWaiting() async throws {
        try await withService { service, clock in
            let recorder = TimelineRecorder()
            // No `backlog` given: the client is taken to have nothing waiting.
            let client = TimelineClient(id: recorder.id, pacing: .adaptive, appends: true, deliver: recorder.client.deliver)
            await service.watch(timelineSession(), after: nil, client: client)
            await ingest([text("m", "a")], service, clock)
            let first = recorder.messages.count
            // The fastest pace: the next growth goes out at once, as an append.
            await ingest([text("m", "ab")], service, clock)
            #expect(recorder.messages.count == first + 1)
            #expect(recorder.messages.last == .timelineAppend(sessionId: "s-1", itemId: "m", offset: 1, text: "b"))
        }
    }

    /// Review I1: an id the store dropped may come back as another item. What the client held
    /// of the old text does not count: the new item goes whole, once, and nothing empty goes.
    @Test func anIdThatComesBackAfterItWasDroppedGoesWhole() async throws {
        var settings = TimelineService.Settings()
        settings.maxItems = 1
        let clock = StepClock()
        let service = TimelineService(settings: settings, sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }, now: { clock.now }, log: { _ in })
        defer { Task { await service.remove(sessionId: "s-1") } }
        let client = AppendingClient()
        await service.watch(timelineSession(), after: nil, client: client.client)
        await ingest([text("m", "")], service, clock)
        await ingest([text("x", "next")], service, clock)
        let plan = TimelineItem(id: "m", at: Self.at, kind: .plan([]))
        await ingest([plan], service, clock)
        for _ in 0..<3 {
            clock.advance(.milliseconds(300))
            await service.tick("s-1")
        }
        #expect(client.messages.filter { $0 == .timeline(sessionId: "s-1", items: [plan], reset: false) }.count == 1)
        #expect(!client.messages.dropFirst().contains(.timeline(sessionId: "s-1", items: [], reset: false)))
        // A text under that id again: whole, not an append to what was dropped.
        await ingest([text("m", "ab")], service, clock)
        #expect(client.messages.last == .timeline(sessionId: "s-1", items: [text("m", "ab")], reset: false))
    }

    @Test func anOlderClientGetsWholeItemsAtMostEveryQuarterSecond() async throws {
        try await withService { service, clock in
            let client = AppendingClient(pacing: .slow, appends: false)
            await service.watch(timelineSession(), after: nil, client: client.client)
            await ingest([text("m", "a")], service, clock, wait: .milliseconds(200))
            await service.tick("s-1")
            #expect(client.messages.count == 1)
            await ingest([text("m", "ab")], service, clock)
            #expect(client.messages.last == .timeline(sessionId: "s-1", items: [text("m", "ab")], reset: false))
        }
    }

    @Test func aResetForgetsWhatTheClientHeld() async throws {
        try await withService { service, clock in
            let client = AppendingClient()
            await service.watch(timelineSession(), after: nil, client: client.client)
            await ingest([text("m", "He")], service, clock)
            clock.advance(.milliseconds(50))
            await service.ingest(sessionId: "s-1", items: [text("m", "Hel")], reset: true)
            await ingest([text("m", "Hell")], service, clock)
            #expect(client.messages.suffix(2) == [
                .timeline(sessionId: "s-1", items: [text("m", "Hel")], reset: true),
                .timelineAppend(sessionId: "s-1", itemId: "m", offset: 3, text: "l"),
            ])
        }
    }

    @Test func onlyTheNewestTextsAreRemembered() async throws {
        try await withService { service, clock in
            let client = AppendingClient()
            await service.watch(timelineSession(), after: nil, client: client.client)
            let first = (0...Watcher.maxSentTexts).map { text("m\($0)", "x") }
            await ingest(first, service, clock)
            await ingest([text("m0", "xy"), text("m\(Watcher.maxSentTexts)", "xy")], service, clock)
            #expect(client.messages.suffix(2) == [
                .timeline(sessionId: "s-1", items: [text("m0", "xy")], reset: false),
                .timelineAppend(sessionId: "s-1", itemId: "m\(Watcher.maxSentTexts)", offset: 1, text: "y"),
            ])
        }
    }

    @Test func aClientThatCannotTakeAnAppendLosesItsWatch() async throws {
        try await withService { service, clock in
            let client = AppendingClient()
            await service.watch(timelineSession(), after: nil, client: client.client)
            await ingest([text("m", "a")], service, clock)
            client.refuse()
            await ingest([text("m", "ab")], service, clock)
            #expect(await service.watcherCount("s-1") == 0)
        }
    }

    @Test func aPrefixStaysWithinItsBytesAndTakesAtLeastOneScalar() {
        let scalars = Substring("aé€😀").unicodeScalars
        #expect(String(TimelineService.prefix(of: scalars, bytes: 3)) == "aé")
        #expect(String(TimelineService.prefix(of: scalars, bytes: 5)) == "aé")
        #expect(String(TimelineService.prefix(of: scalars, bytes: 6)) == "aé€")
        #expect(String(TimelineService.prefix(of: scalars.dropFirst(3), bytes: 1)) == "😀")
    }

    @Test func onlyTextAddedAtTheEndIsAnExtension() {
        let base = text("m", "He")
        #expect(text("m", "Hello").extends(base))
        #expect(text("m", "He").extends(base))
        #expect(!text("m", "Ha").extends(base))
        #expect(!TimelineItem(id: "m", at: Self.at, kind: .userMessage(text: "Hello")).extends(base))
        #expect(!TimelineItem(id: "m", at: Self.at.addingTimeInterval(1), kind: .assistantText(text: "Hello")).extends(base))
        let notice = TimelineItem(id: "n", at: Self.at, kind: .notice(text: "a"))
        #expect(TimelineItem(id: "n", at: Self.at, kind: .notice(text: "ab")).extends(notice))
        let user = TimelineItem(id: "u", at: Self.at, kind: .userMessage(text: "a"))
        #expect(TimelineItem(id: "u", at: Self.at, kind: .userMessage(text: "ab")).extends(user))
        let plan = TimelineItem(id: "p", at: Self.at, kind: .plan([]))
        #expect(!plan.extends(plan))
        #expect(TimelineItem.Kind.unknown.withAppendableText("x") == nil)
        #expect(TimelineItem.Kind.unknown.appendableText == nil)
    }
}

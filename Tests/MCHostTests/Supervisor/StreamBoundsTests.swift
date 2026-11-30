import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A stream that sends `initial`, then one `ping` line for each `drip()`, until it is cancelled.
final class DripHTTP: HTTPExchanging, HTTPStreaming, Sendable {
    private let initial: [String]
    private let state = Mutex<(consumed: Int, dripped: Int, drips: AsyncStream<Void>.Continuation?)>((0, 0, nil))

    init(_ initial: [String]) {
        self.initial = initial
    }

    var consumed: Int { state.withLock { $0.consumed } }
    var dripped: Int { state.withLock { $0.dripped } }

    func drip() {
        state.withLock { state in
            state.dripped += 1
            state.drips?.yield()
        }
    }

    func post(_ url: URL, body: Data, headers: [String: String]) async throws -> HTTPReply {
        Responses.text("whole")
    }

    func stream(_ url: URL, body: Data, headers: [String: String], onLine: (String) async throws -> Void) async throws
        -> HTTPReply
    {
        let (drips, continuation) = AsyncStream<Void>.makeStream()
        state.withLock { $0.drips = continuation }
        for line in initial {
            try await onLine(line)
            state.withLock { $0.consumed += 1 }
        }
        for await _ in drips {
            try await onLine("event: ping")
            state.withLock { $0.consumed += 1 }
        }
        throw CancellationError()
    }
}

/// A11 review: a streamed answer's bounds. Held-back text leaves when its pace runs out; a
/// stream that ends part way is charged what it reported; a stalled or endless one ends.
@Suite(.timeLimit(.minutes(1))) struct StreamBoundsTests {
    static let price = ModelPrice.of(SupervisorRunKind.chat.model)

    static func charged(_ input: Int, _ output: Int) -> Double {
        var usage = SupervisorUsage()
        usage.inputTokens = input
        usage.outputTokens = output
        return price.cost(usage) * BudgetPolicy.costMargin
    }

    static func errorEvent(_ type: String) -> String {
        SSE.data(.object(["type": .string("error"), "error": .object(["type": .string(type), "message": .string("x")])]))
    }

    /// One streamed turn of the API brain over `http`: its events and what its gate settled.
    static func turn(_ http: some HTTPExchanging & HTTPStreaming, client: AnthropicClient? = nil) async throws
        -> (events: [BrainEvent], gate: BrainGate)
    {
        let project = try TempProject()
        defer { project.cleanup() }
        let gate = BrainGate()
        var turn = APIBrainTests.turn(project, gate: gate)
        turn.streams = true
        let brain = APIBrain(agent: SupervisorAgent(client: client ?? AnthropicClient(http: http), keys: FakeKeys()))
        return (await events(of: brain.turn(turn)), gate)
    }

    // MARK: - The pace

    @Test func textThePaceHeldBackLeavesWhenThePaceRunsOut() async throws {
        let rig = try DraftRig(brain: GateBrain(progress: [.textDelta("Hel"), .textDelta("lo")]), ticking: false)
        defer { rig.cleanup() }
        let waits = Mutex<[TimeInterval]>([])
        let clock = rig.clock
        await rig.service.useDraftSleep { wait in
            waits.withLock { $0.append(wait) }
            clock.advance(by: wait)
        }
        await rig.open()
        _ = await rig.service.handle(.sendSupervisorMessage(text: "Hi", context: nil), client: rig.reader.outbox)
        let global = ThreadMessage.globalThread
        // The turn is still held: nothing else will come, yet the tail arrives after one pace.
        #expect(await rig.reader.waitFor { $0.contains { if case .threadDelta(_, _, 3, "lo") = $0 { true } else { false } } })
        let id = try #require(rig.reader.messages.draftId)
        #expect(rig.reader.messages.filter { $0.streamed } == [
            .threadDelta(thread: global, messageId: id, offset: 0, text: "Hel"),
            .threadDelta(thread: global, messageId: id, offset: 3, text: "lo"),
        ])
        // One wait, of the pace (a date's rounding aside).
        let slept = waits.withLock { $0 }
        #expect(slept.count == 1 && abs(slept[0] - DeltaPacer.fastest) < ThreadDraft.slack)
        #expect(await rig.service.draftFlushes.isEmpty)
        rig.brain.release(.global)
        await rig.service.waitForRuns()
    }

    @Test func aFlushStillWaitingWhenTheTurnEndsIsCancelled() async throws {
        let rig = try DraftRig(brain: GateBrain(progress: [.textDelta("Hel"), .textDelta("lo")]), ticking: false)
        defer { rig.cleanup() }
        let waiting = Mutex(false)
        await rig.service.useDraftSleep { _ in
            waiting.withLock { $0 = true }
            try? await Task.sleep(for: .seconds(600))
        }
        await rig.open()
        _ = await rig.service.handle(.sendSupervisorMessage(text: "Hi", context: nil), client: rig.reader.outbox)
        #expect(await eventually { waiting.withLock { $0 } })
        rig.brain.release(.global)
        await rig.service.waitForRuns()
        #expect(await eventually { await rig.service.draftFlushes.isEmpty })
        // The whole reply carries the tail; no late delta follows it.
        #expect(!rig.reader.messages.contains { if case .threadDelta(_, _, 3, _) = $0 { true } else { false } })
        await rig.service.flushDue(ThreadMessage.globalThread, run: UUID())
    }

    // MARK: - An error part way

    @Test func anOverloadPartWayIsChargedWhatTheStreamReportedAndBacksOff() async throws {
        let lines = SSE.start(input: 1000) + SSE.textBlock(0, ["Hi"]) + [Self.errorEvent("overloaded_error")]
        let (events, gate) = try await Self.turn(FakeStreamHTTP([.lines(lines)]))
        #expect(events.last == .failed(.api(.rateLimited)))
        #expect(gate.charged == [Self.charged(1000, 1)] && gate.charged[0] < gate.reserved[0])
        // Any other error event is a bad response, charged the same way; one before any usage, its reservation.
        let other = try await Self.turn(FakeStreamHTTP([.lines(SSE.start(input: 500) + [Self.errorEvent("api_error")])]))
        #expect(other.events.last == .failed(.api(.badResponse("the stream ended with an error"))))
        #expect(other.gate.charged == [Self.charged(500, 1)])
        let early = try await Self.turn(FakeStreamHTTP([.lines([Self.errorEvent("rate_limit_error")])]))
        #expect(early.events.last == .failed(.api(.rateLimited)) && early.gate.charged == early.gate.reserved)
        // A lost connection part way is charged its reservation; a report above it never more.
        let lost = try await Self.turn(FakeStreamHTTP([.linesThenFail(SSE.start())]))
        #expect(lost.events.last == .failed(.api(.transport)) && lost.gate.charged == lost.gate.reserved)
        let huge = try await Self.turn(FakeStreamHTTP([.lines(SSE.start(input: 1e9) + [Self.errorEvent("api_error")])]))
        #expect(huge.gate.charged == huge.gate.reserved)
        let cut = try await Self.turn(FakeStreamHTTP([.lines(SSE.start(input: 800) + SSE.textBlock(0, ["Hi"]))]))
        #expect(cut.events.last == .failed(.api(.badResponse("the stream ended early"))) && cut.gate.charged == [Self.charged(800, 1)])
    }

    @Test func aStreamedOverloadBacksOffLikeA529() async throws {
        let project = try TempProject()
        defer { project.cleanup() }
        let listed = [project.info]
        let http = FakeStreamHTTP([.lines(SSE.start() + [Self.errorEvent("overloaded_error")])])
        let service = SupervisorService(
            store: try Store(path: ":memory:"), keys: FakeKeys(), budget: SupervisorBudgetConfig(billingDay: 1),
            projects: { listed }, timeline: { _ in [] }, runner: SupervisorFakeGit(), git: .fake, http: http, clock: { Date() },
            calendar: TestCalendar.utc, log: { _ in })
        _ = await service.handle(.sendSupervisorMessage(text: "Hi", context: nil), client: nil)
        await service.waitForRuns()
        #expect(http.bodies.count == 1 && http.bodies[0]["stream"] == .bool(true))
        #expect(await service.backoffUntil != nil)
        let refused = await service.handle(.sendSupervisorMessage(text: "Again", context: nil), client: nil)
        #expect(refused.first?.errorText?.hasPrefix("the API is rate limited") == true)
    }

    // MARK: - Timeouts

    /// A client over `http` whose clock moves only when its watch sleeps; `drip` sends a line at each sleep.
    static func watched(_ http: DripHTTP, drip: Bool) -> AnthropicClient {
        let date = TestDate()
        var client = AnthropicClient(http: http)
        client.clock = { date.now }
        client.sleep = { wait in
            // The stream has read what it was sent before the clock moves.
            _ = await eventually { http.consumed >= http.dripped + SSE.start().count }
            date.advance(by: drip ? min(wait, 20) : wait)
            if drip { http.drip() }
        }
        return client
    }

    @Test func aStalledStreamEndsAfterItsIdleTimeoutAndIsChargedWhatItReported() async throws {
        let http = DripHTTP(SSE.start(input: 700))
        let (events, gate) = try await Self.turn(http, client: Self.watched(http, drip: false))
        #expect(events.last == .failed(.api(.badResponse(AnthropicClient.stalled))))
        #expect(gate.charged == [Self.charged(700, 1)])
    }

    @Test func anEndlessStreamEndsAtItsOverallCap() async throws {
        let http = DripHTTP(SSE.start(input: 600))
        let (events, gate) = try await Self.turn(http, client: Self.watched(http, drip: true))
        #expect(events.last == .failed(.api(.badResponse(AnthropicClient.tooLong))))
        #expect(gate.charged == [Self.charged(600, 1)])
        // Every line kept it from stalling: it ran the whole 300 s, at most 20 s at a time.
        #expect(http.dripped >= Int(AnthropicClient.streamTotalTimeout / 20))
    }

    @Test func theStreamingSessionHasTheStreamsTimeouts() {
        let configuration = URLSessionExchanger.streamConfiguration(URLSessionExchanger.makeConfiguration())
        #expect(configuration.timeoutIntervalForRequest == AnthropicClient.streamIdleTimeout)
        #expect(configuration.timeoutIntervalForResource == AnthropicClient.streamTotalTimeout + 10)
        #expect(configuration.urlCache == nil && configuration.httpCookieStorage == nil)
        #expect(AnthropicClient.streamIdleTimeout == 30 && AnthropicClient.streamTotalTimeout == 300)
    }
}

import Foundation
import MCCore
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A started engine with one Claude session over a `FeedTransport`, a watcher of its
/// conversation and a subscriber of its events, all on `VirtualTime`. Nothing on the paths
/// under test may wait on the real clock: the virtual one only moves when the test moves it.
struct LatencyRig {
    /// Rules that cover no command: every tool call is the user's to decide.
    static let askEverything = RuleEngine(
        policy: Policy(allowCommands: [], escalateCommands: []), home: "/tmp/octopod-scripted/home")

    let h: EngineHarness
    let time: VirtualTime
    let timeline: TimelineService
    let transport: FeedTransport
    let id: String
    let client = TimelineRecorder()
    let events: StreamRecorder

    var engine: HostEngine { h.engine }

    /// `pushInterval` is the timeline service's pacing per watcher; `.zero` leaves only the
    /// engine's own coalescing between the agent and the watcher.
    /// `agedWatch`: the watch's answer is a second old when the test begins, as for a client
    /// that watched long before the first token; false leaves it at the test's start.
    static func make(
        pushInterval: Duration = TimelineService.Settings().pushInterval, agedWatch: Bool = true
    ) async throws -> LatencyRig {
        let time = VirtualTime()
        var settings = TimelineService.Settings()
        settings.pushInterval = pushInterval
        let timeline = TimelineService(
            roots: [:], locate: { _ in nil }, makeParser: { _ in FakeParser() }, settings: settings,
            sleep: { duration in
                await time.sleep(duration, tag: "service")
                try Task.checkCancellation()
            },
            now: { time.instant }, log: { _ in })
        let made = Mutex<[FeedTransport]>([])
        let runtime = AgentRuntime(
            makeTransport: { spec in
                HomeGuard.assertIsolated(spec)
                let transport = FeedTransport()
                made.withLock { $0.append(transport) }
                return transport
            },
            makeSession: { launch, makeTransport in
                HomeGuard.assertIsolated(launch)
                return DriveScripts.drivers[launch.agent]?(launch, makeTransport)
            },
            clock: { Date() })
        let h = try EngineHarness(timeline: timeline, runtime: runtime, rules: askEverything)
        time.attach(h.clock)
        try await h.engine.start()
        await h.engine.useFlushWait { await time.sleep($0, tag: "flush") }
        let id = try await h.start()
        let transport = try #require(made.withLock { $0.last })
        #expect(await eventually { transport.isReady })
        let events = await h.subscribe()
        let rig = LatencyRig(h: h, time: time, timeline: timeline, transport: transport, id: id, events: events)
        let session = try #require(await h.sessions().first { $0.id == id })
        await timeline.watch(session, after: nil, client: rig.client.client)
        await rig.settle()
        if agedWatch {
            time.advance(.seconds(1))
            await rig.settle()
        }
        return rig
    }

    func finish() {
        events.cancel()
        h.cleanup()
    }

    // MARK: Lines the agent writes

    func line(_ object: JSONValue) -> String {
        ScriptMatcher.text(object)
    }

    /// A turn starts and a text block opens: what comes before the first delta.
    func openTextBlock() {
        transport.feed(line([
            "type": "system", "subtype": "init", "cwd": .string(h.projectPath), "session_id": .string(id),
            "tools": [], "mcp_servers": [], "model": "claude-opus-5-5", "permissionMode": "default", "apiKeySource": "none",
            "claude_code_version": "2.1.332", "uuid": "00000000-0000-4000-8000-0000000000b3",
        ]))
        transport.feed(line([
            "type": "stream_event", "session_id": .string(id), "parent_tool_use_id": .null,
            "event": ["type": "message_start", "message": [
                "model": "claude-opus-5-5", "id": "msg_01", "type": "message", "role": "assistant", "content": [],
            ]],
        ]))
        transport.feed(line([
            "type": "stream_event", "session_id": .string(id), "parent_tool_use_id": .null, "api_message_id": "msg_01",
            "event": ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
        ]))
    }

    func delta(_ text: String) -> String {
        line([
            "type": "stream_event", "session_id": .string(id), "parent_tool_use_id": .null, "api_message_id": "msg_01",
            "event": ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": .string(text)]],
        ])
    }

    /// The tool call and its `can_use_tool`, as the recorded permission turn has them.
    func askToRun() {
        transport.feed(line([
            "type": "assistant", "parent_tool_use_id": .null, "session_id": .string(id),
            "uuid": "00000000-0000-4000-8000-0000000000c1",
            "message": [
                "model": "claude-opus-5-5", "id": "msg_02", "type": "message", "role": "assistant",
                "content": [["type": "tool_use", "id": "toolu_f1", "name": "Bash", "input": ["command": "echo hi"]]],
            ],
        ]))
        transport.feed(line([
            "type": "control_request", "request_id": "f1",
            "request": [
                "subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "echo hi"], "tool_use_id": "toolu_f1",
            ],
        ]))
    }

    /// Claude's success answer to the control request it was sent with `requestId`.
    func answer(_ requestId: JSONValue, with response: JSONValue = [:]) {
        transport.feed(line([
            "type": "control_response",
            "response": ["subtype": "success", "request_id": requestId, "response": response],
        ]))
    }

    // MARK: Measuring

    /// Every wait the engine and the service have scheduled is registered with `time`: the
    /// flush the engine holds (`flushScheduled`), the service's tick loop and its paced push.
    /// A sleeper registers in its own task; one that registered after the next `advance`
    /// would wake late, so each step waits for this first.
    func settle() async {
        #expect(await eventually {
            let flush = await engine.flushScheduled(for: id) ? 1 : 0
            let service = (await timeline.isTailing(id) ? 1 : 0) + (await timeline.hasPacedPush(id) ? 1 : 0)
            return time.sleeping("flush") == flush && time.sleeping("service") == service
        })
    }

    /// The assistant texts the watcher was sent, one per message that carried any.
    var texts: [String] {
        client.messages.compactMap { message in
            guard case .timeline(_, let items, false) = message else { return nil }
            return items.compactMap { item in
                if case .assistantText(let text) = item.kind { return text }
                return nil
            }.last
        }
    }

    /// The virtual time from `cause` until `arrived` holds. The clock stands still at first,
    /// for 500 polls (at least 5 s of real time); only if nothing arrives does it move, 10 ms
    /// at a time, so a path that waits on it shows as a delay instead of a hang. What a zero
    /// proves: nothing on the path waits on the virtual clocks (the engine's clock, its flush,
    /// the service's pacing and tick). A real sleep shorter than that grace would still read
    /// as zero; the tests that can check it right after the call do (`decide`).
    func virtualDelay(_ cause: () async -> Void, until arrived: @escaping @Sendable () async -> Bool) async -> Duration {
        let start = time.elapsed
        await cause()
        if await Self.poll(arrived, times: 500) { return time.elapsed - start }
        for _ in 0..<100 {
            time.advance(.milliseconds(10))
            if await Self.poll(arrived, times: 20) { break }
        }
        return time.elapsed - start
    }

    private static func poll(_ condition: @Sendable () async -> Bool, times: Int) async -> Bool {
        for _ in 0..<times {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }
}

/// Spec §8a.1 and §8a.2 on the host: what leaves it at once, and how often streamed text
/// does. A scripted Claude on virtual time: the engine may not sleep or poll on these paths.
@Suite(.timeLimit(.minutes(1))) struct HostLatencyTests {
    @Test func theFirstDeltaLeavesTheHostAtOnce() async throws {
        let rig = try await LatencyRig.make()
        defer { rig.finish() }
        rig.openTextBlock()
        let delay = await rig.virtualDelay({ rig.transport.feed(rig.delta("h")) }, until: { rig.texts.last == "h" })
        #expect(delay == .zero)
    }

    /// The worst case for a first token: it arrives 1 ms after the watcher's last message,
    /// so the 50 ms pace holds it back. It leaves the moment the pace runs out (50 ms after
    /// that message), not on the service's next 100 ms tick.
    @Test func aFirstDeltaHeldByThePaceLeavesWhenThePaceRunsOut() async throws {
        let rig = try await LatencyRig.make(agedWatch: false)
        defer { rig.finish() }
        rig.openTextBlock()
        rig.time.advance(.milliseconds(1))
        rig.transport.feed(rig.delta("h"))
        #expect(await eventually { await rig.timeline.itemCount(rig.id) == 1 })
        await rig.settle()
        // The paced push is due when the watch's answer is 50 ms old; the tick at 100 ms.
        #expect(rig.time.deadlines("service") == [.milliseconds(50), .milliseconds(100)])
        rig.time.advance(.milliseconds(48))
        await rig.settle()
        #expect(rig.texts.isEmpty)
        rig.time.advance(.milliseconds(1))
        #expect(await eventually { rig.texts == ["h"] })
        #expect(rig.time.elapsed == .milliseconds(50))
    }

    /// 200 deltas a second for a second: at most one message every 50 ms of the engine's
    /// time (the first at once), each with all the text so far, and the rest once the
    /// interval passes. With the service's own pacing (what a client sees) and without it
    /// (the engine's coalescing alone).
    @Test(arguments: [TimelineService.Settings().pushInterval, .zero])
    func laterDeltasLeaveAtMostEveryFiftyMilliseconds(pushInterval: Duration) async throws {
        let rig = try await LatencyRig.make(pushInterval: pushInterval)
        defer { rig.finish() }
        rig.openTextBlock()
        await rig.settle()
        for n in 0..<200 {
            if n > 0 {
                rig.time.advance(.milliseconds(5))
                // What woke has run, and what it scheduled is registered.
                await rig.settle()
            }
            rig.transport.feed(rig.delta("x"))
            #expect(await eventually { await rig.engine.streamedBytes(of: rig.id) == n + 1 })
            await rig.settle()
        }
        // The last of it goes out once its interval has passed.
        rig.time.advance(.milliseconds(100))
        let full = String(repeating: "x", count: 200)
        #expect(await eventually { rig.texts.last == full })
        let texts = rig.texts
        // The same count on every run: the first at once, then one per 50 ms of engine time.
        #expect(texts.count == 21, "\(texts.count) messages")
        #expect(texts.first == "x")
        // Each message has everything up to its moment: the text only grows.
        #expect(zip(texts, texts.dropFirst()).allSatisfy { $1.count > $0.count && $1.hasPrefix($0) })
    }

    @Test func anApprovalReachesClientsWithoutWaiting() async throws {
        let rig = try await LatencyRig.make()
        defer { rig.finish() }
        let delay = await rig.virtualDelay({ rig.askToRun() }, until: { rig.events.events.contains { $0.createdDecision != nil } })
        #expect(delay == .zero)
    }

    /// The answer is written to the agent before `decide` returns: nothing waits in between.
    @Test func aDecisionReachesTheAgentWithoutWaiting() async throws {
        let rig = try await LatencyRig.make()
        defer { rig.finish() }
        rig.askToRun()
        #expect(await eventually { await !rig.h.pendingDecisions().isEmpty })
        let pending = try #require(await rig.h.pendingDecisions().first)
        let before = rig.time.elapsed
        #expect(await rig.engine.handle(.decide(id: pending.id, verdict: .allow, message: nil)) == [])
        let answers = rig.transport.written.filter { $0["type"] == "control_response" && $0["response"]?["request_id"] == "f1" }
        #expect(answers.count == 1)
        #expect(rig.time.elapsed == before)
    }

    /// The interrupt is written to the agent as soon as the host reads it (spec §8a.1: within
    /// 20 ms; here no virtual time passes at all).
    @Test func anInterruptReachesTheAgentWithoutWaiting() async throws {
        let rig = try await LatencyRig.make()
        defer { rig.finish() }
        rig.openTextBlock()
        rig.transport.feed(rig.delta("working"))
        #expect(await eventually { await rig.h.status(rig.id) == .working })
        let replies = Mutex<[ServerMessage]?>(nil)
        let asked = await rig.virtualDelay({
            Task {
                let answer = await rig.engine.handle(.interrupt(sessionId: rig.id))
                replies.withLock { $0 = answer }
            }
        }, until: { rig.transport.requests("interrupt").count == 1 })
        #expect(asked == .zero)
        let sent = try #require(rig.transport.requests("interrupt").first)
        rig.answer(sent["request_id"] ?? .null)
        #expect(await eventually { replies.withLock { $0 } != nil })
    }

    /// The host confirms a sent message (`inputState`) without waiting: the user's line is
    /// written to the agent and the confirmation comes back with no virtual time passed.
    @Test func aSentMessageIsConfirmedWithoutWaiting() async throws {
        let rig = try await LatencyRig.make()
        defer { rig.finish() }
        let clientId = UUID()
        let replies = Mutex<[ServerMessage]?>(nil)
        let confirmed = await rig.virtualDelay({
            Task {
                let answer = await rig.engine.handle(.sendText(sessionId: rig.id, text: "fix the test", clientId: clientId))
                replies.withLock { $0 = answer }
            }
        }, until: { replies.withLock { $0 } != nil })
        #expect(confirmed == .zero)
        #expect(rig.transport.written.contains { $0["type"] == "user" })
        let states = (replies.withLock { $0 } ?? []).compactMap { reply -> InputState? in
            if case .inputState(let session, let id, let state) = reply, session == rig.id, id == clientId { return state }
            return nil
        }
        #expect(states == [.delivered] || states == [.queued], "\(String(describing: replies.withLock { $0 }))")
    }

    /// A paced push still waiting is cancelled, and sends nothing, when the watcher goes
    /// (unwatch, a client that went) or the session is removed.
    @Test(arguments: ["unwatch", "clientGone", "remove"])
    func aWaitingPacedPushIsCancelledWithItsWatcher(_ how: String) async throws {
        let rig = try await LatencyRig.make(agedWatch: false)
        defer { rig.finish() }
        rig.openTextBlock()
        rig.time.advance(.milliseconds(1))
        rig.transport.feed(rig.delta("h"))
        #expect(await eventually { await rig.timeline.itemCount(rig.id) == 1 })
        await rig.settle()
        #expect(await rig.timeline.hasPacedPush(rig.id))
        switch how {
        case "unwatch": await rig.timeline.unwatch(sessionId: rig.id, clientId: rig.client.id)
        case "clientGone": await rig.timeline.clientGone(rig.client.id)
        default: await rig.timeline.remove(sessionId: rig.id)
        }
        #expect(await !rig.timeline.hasPacedPush(rig.id))
        #expect(await eventually { rig.time.sleeping("service") == 0 })
        // Nothing is left to wake: moving the time on sends nothing.
        rig.time.advance(.milliseconds(200))
        #expect(rig.texts.isEmpty)
    }

    /// The Agents view's Stop and its task output (`stopTask`, `taskOutput`) reach the agent
    /// as soon as the host reads them, and the answer goes back as soon as the agent gives it.
    @Test(arguments: [("stop_task", SessionCommand.stopTask(id: "b1")), ("get_task_output", .taskOutput(id: "b1"))])
    func theAgentsViewsRequestsReachTheAgentWithoutWaiting(subtype: String, command: SessionCommand) async throws {
        let rig = try await LatencyRig.make()
        defer { rig.finish() }
        let request = UUID()
        let replies = Mutex<[ServerMessage]?>(nil)
        let asked = await rig.virtualDelay({
            Task {
                let answer = await rig.engine.handle(.runCommand(sessionId: rig.id, command: command, requestId: request))
                replies.withLock { $0 = answer }
            }
        }, until: { rig.transport.requests(subtype).count == 1 })
        #expect(asked == .zero)
        let sent = try #require(rig.transport.requests(subtype).first)
        #expect(sent["request"]?["task_id"] == "b1")
        let answered = await rig.virtualDelay({
            rig.answer(sent["request_id"] ?? .null, with: ["output": "line 1\nline 2"])
        }, until: { replies.withLock { $0 } != nil })
        #expect(answered == .zero)
        let reply = try #require(replies.withLock { $0 }?.first)
        guard case .commandOutput(let session, _, _, let requestId) = reply else {
            Issue.record("not a command output: \(reply)")
            return
        }
        #expect(session == rig.id && requestId == request)
    }
}

/// The U11 review: the Agents view's Stop and its task output over the degraded link (spec
/// §8a.1, 150 ms round trip and 1% loss, with 5 MB of history queued). The request goes to
/// the interactive lane and its answer (`commandOutput`) comes back on it; the user waits
/// for the request's way there (one way plus a lost segment's stall), the host (nothing:
/// `theAgentsViewsRequestsReachTheAgentWithoutWaiting`), and the answer's 95th percentile.
/// The Interrupt row's budget applies: 600 ms.
@Suite(.timeLimit(.minutes(10))) struct AgentsViewDegradedLinkTests {
    static let budget: Duration = .milliseconds(600)

    /// The 95th percentile of a 600-byte interactive reply under history, over 20 seeds of
    /// 30 s each: computed once, on the link's virtual clock.
    static let replyP95: Duration = {
        var latencies: [Duration] = []
        for seed in UInt64(1)...20 {
            latencies += probe(DegradedLink.degraded(stall: .milliseconds(225), seed: seed))
        }
        let sorted = latencies.sorted()
        return sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)]
    }()

    /// History (timeline messages of 32 KiB of JSON) fills the push lane as fast as it takes
    /// it; a 600-byte reply goes into the interactive lane every second.
    private static func probe(_ link: DegradedLink) -> [Duration] {
        var run = link.run()
        let limit: Duration = .seconds(30)
        var (nextLoad, nextProbe) = (0, Duration.seconds(1))
        var probes: [(line: Data, at: Duration)] = []
        while run.elapsed < limit {
            while nextLoad < 5_000_000 / 32_768, run.scheduler.hasRoom(in: .push) {
                run.scheduler.enqueue(DegradedLink.line(nextLoad, bytes: 32_768, text: true), in: .push)
                nextLoad += 1
            }
            if run.elapsed >= nextProbe, run.elapsed < limit - .seconds(3) {
                let line = DegradedLink.line(1_000_000 + probes.count, bytes: 600, text: true)
                run.scheduler.enqueue(line, in: .interactive)
                probes.append((line, run.elapsed))
                nextProbe += .seconds(1)
            }
            run.step()
        }
        return probes.map { probe in run.arrivals[probe.line].map { $0 - probe.at } ?? limit }
    }

    @Test(arguments: [SessionCommand.stopTask(id: "b1"), .taskOutput(id: "b1")])
    func stopAndTaskOutputAnswerWithinTheBudgetWhileHistoryStreams(command: SessionCommand) {
        let request = ClientMessage.runCommand(sessionId: "s", command: command, requestId: UUID())
        #expect(!request.isSlowRequest)
        let reply = ServerMessage.commandOutput(sessionId: "s", command: command.name, output: .done, requestId: UUID())
        #expect(reply.pushLane(.interactive) == .interactive)
        let link = DegradedLink.degraded
        let total = link.oneWayDelay + link.retransmitStall + Self.replyP95
        #expect(total <= Self.budget, "\(total)")
    }
}

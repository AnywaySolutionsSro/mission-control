import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// The host's side of a streamed reply: the draft, the squash, and the API brain's progress.
@Suite(.timeLimit(.minutes(1))) struct ThreadDraftTests {
    static let (thread, id, run, client) = ("mc:global", UUID(), UUID(), UUID())
    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func deltasAppendByScalarsAndArePacedToTheClient() {
        var draft = ThreadDraft(thread: Self.thread, messageId: Self.id, run: Self.run)
        #expect(draft.delta(for: Self.client, backlog: 0, now: Self.start, force: false) == nil)
        draft.append("Héllo ")
        // The first delta goes at once.
        #expect(draft.delta(for: Self.client, backlog: 0, now: Self.start, force: false)
            == .threadDelta(thread: Self.thread, messageId: Self.id, offset: 0, text: "Héllo "))
        draft.append("wörld")
        // Within the pace it waits, unless forced; a backlog widens the pace.
        #expect(draft.delta(for: Self.client, backlog: 0, now: Self.start.addingTimeInterval(0.01), force: false) == nil)
        #expect(draft.delta(for: Self.client, backlog: 8, now: Self.start.addingTimeInterval(0.06), force: false) == nil)
        #expect(draft.delta(for: Self.client, backlog: 0, now: Self.start.addingTimeInterval(0.06), force: false)
            == .threadDelta(thread: Self.thread, messageId: Self.id, offset: 6, text: "wörld"))
        draft.append("!")
        #expect(draft.delta(for: Self.client, backlog: 0, now: Self.start.addingTimeInterval(0.07), force: true)
            == .threadDelta(thread: Self.thread, messageId: Self.id, offset: 11, text: "!"))
        // A new request starts the text again: every client's next delta is at 0.
        draft.restart()
        draft.append("Final")
        #expect(draft.delta(for: Self.client, backlog: 0, now: Self.start.addingTimeInterval(0.08), force: false)
            == .threadDelta(thread: Self.thread, messageId: Self.id, offset: 0, text: "Final"))
    }

    @Test func modelTextIsCleanedAndBoundedAsItComes() {
        var draft = ThreadDraft(thread: Self.thread, messageId: Self.id, run: Self.run)
        draft.append("a\r")
        draft.append("\nb\u{202E}c")
        draft.append("")
        #expect(draft.text == "a\nbc" && draft.scalars == 4)
        draft.append(String(repeating: "é", count: ThreadStreamWire.maxDraftBytes))
        #expect(draft.text.utf8.count <= ThreadStreamWire.maxDraftBytes && draft.text.utf8.count >= ThreadStreamWire.maxDraftBytes - 1)
        let full = draft.scalars
        draft.append("more")
        #expect(draft.scalars == full)
    }

    @Test func contiguousDeltasToOneReplyMergeWhileTheyWait() {
        let other = UUID()
        func delta(_ offset: Int, _ text: String, id: UUID = Self.id) -> ServerMessage {
            .threadDelta(thread: Self.thread, messageId: id, offset: offset, text: text)
        }
        var queue: [ServerMessage] = []
        OutboxSquash.enqueue(delta(0, "He"), into: &queue)
        OutboxSquash.enqueue(.pong(nonce: 1), into: &queue)
        OutboxSquash.enqueue(delta(2, "llo"), into: &queue)
        OutboxSquash.enqueue(delta(0, "x", id: other), into: &queue)
        #expect(queue == [delta(0, "Hello"), .pong(nonce: 1), delta(0, "x", id: other)])
        // Not across a gap, the reply's activity, the whole reply, or an opaque slot.
        OutboxSquash.enqueue(delta(9, "gap"), into: &queue)
        #expect(queue.count == 4)
        let activity = ServerMessage.threadActivity(thread: Self.thread, messageId: Self.id, activity: .ended)
        var after: [ServerMessage] = [delta(0, "a"), activity]
        OutboxSquash.enqueue(delta(1, "b"), into: &after)
        #expect(after.count == 3)
        let whole = ThreadMessage(id: Self.id, projectPath: Self.thread, role: .supervisor, body: "ab", at: Self.start, ideaId: nil)
        var replaced: [ServerMessage] = [delta(0, "a"), .threadMessage(whole)]
        OutboxSquash.enqueue(delta(1, "b"), into: &replaced)
        #expect(replaced.count == 3)
        var slots = [OutboxSquash.Slot(message: delta(0, "a"), origin: .queued(0)), OutboxSquash.Slot(message: nil, origin: .queued(1))]
        OutboxSquash.enqueue(delta(1, "b"), into: &slots)
        #expect(slots.count == 3)
        var lone: [ServerMessage] = []
        OutboxSquash.enqueue(delta(3, "c"), into: &lone)
        #expect(lone == [delta(3, "c")] && ServerMessage.threadDelta(thread: "", messageId: Self.id, offset: 0, text: "").isSquashable)
        var long: [ServerMessage] = [delta(0, String(repeating: "x", count: OutboxSquash.maxMergedBytes))]
        OutboxSquash.enqueue(delta(OutboxSquash.maxMergedBytes, "y"), into: &long)
        #expect(long.count == 2)
    }

    @Test func theAPIBrainStreamsItsTextAndToolsAndAskedForAStream() async throws {
        try await APIBrainTests.withProject { project in
            let http = FakeStreamHTTP([
                .lines(SSE.start() + SSE.textBlock(0, ["Reading."]) + SSE.toolBlock(1, name: "list_ideas", json: ["{}"])
                    + SSE.toolBlock(2, name: "no_such_tool", json: ["{}"], id: "toolu_2") + SSE.end("tool_use")),
                .lines(SSE.text(["All ", "done."])),
            ])
            var turn = APIBrainTests.turn(project)
            turn.streams = true
            let all = await events(of: APIBrainTests.brain(http).turn(turn))
            #expect(Array(all.prefix(8)) == [
                .restart, .textDelta("Reading."),
                .activity(toolName: "list_ideas", state: .running), .activity(toolName: "list_ideas", state: .finished),
                .activity(toolName: "tool", state: .running), .activity(toolName: "tool", state: .refused),
                .restart, .textDelta("All "),
            ])
            guard case .finished(let text, _)? = all.last else {
                Issue.record("expected the answer")
                return
            }
            #expect(text == "All done.")
            #expect(http.bodies.allSatisfy { $0["stream"] == .bool(true) } && http.bodies.count == 2 && http.posts == 0)
            // Without `streams` it asks for the whole answer.
            let whole = FakeStreamHTTP([])
            _ = await events(of: APIBrainTests.brain(whole).turn(APIBrainTests.turn(project)))
            #expect(whole.posts == 1 && whole.bodies.isEmpty)
        }
    }

    @Test func aTurnCancelledBeforeItsFirstRequestSendsAndSpendsNothing() async throws {
        try await APIBrainTests.withProject { project in
            let keys = SuspendingKeys()
            let http = FakeStreamHTTP([])
            let gate = BrainGate()
            let brain = APIBrain(agent: SupervisorAgent(client: AnthropicClient(http: http), keys: keys))
            var turn = APIBrainTests.turn(project, gate: gate)
            turn.streams = true
            let stream = brain.turn(turn)
            // The turn waits for its key; the user stops it meanwhile.
            #expect(await eventually { keys.calls == 1 })
            await brain.cancel(thread: turn.thread)
            keys.release()
            #expect(await events(of: stream) == [.failed(.noAnswer(SupervisorAgent.stopped))])
            #expect(http.bodies.isEmpty && http.posts == 0 && gate.reserved.isEmpty && gate.charged.isEmpty)
        }
    }

    @Test func aTurnStoppedWhileItReservesSendsNothingAndIsChargedNothing() async throws {
        try await APIBrainTests.withProject { project in
            let http = FakeStreamHTTP([])
            let entered = Mutex<CheckedContinuation<Void, Never>?>(nil)
            let charged = Mutex<[Double]>([])
            let gate = SupervisorSpendGate(
                reserve: { _ in
                    await withCheckedContinuation { continuation in entered.withLock { $0 = continuation } }
                    return nil
                },
                settle: { _, amount, _ in charged.withLock { $0.append(amount) } })
            let base = APIBrainTests.turn(project)
            var turn = BrainTurn(thread: base.thread, kind: base.kind, origin: base.origin, prompt: base.prompt, tools: base.tools, gate: gate)
            turn.streams = true
            let brain = APIBrainTests.brain(http)
            let stream = brain.turn(turn)
            #expect(await eventually { entered.withLock { $0 } != nil })
            await brain.cancel(thread: turn.thread)
            entered.withLock { $0 }?.resume()
            #expect(await events(of: stream) == [.failed(.noAnswer(SupervisorAgent.stopped))])
            #expect(charged.withLock { $0 } == [0] && http.bodies.isEmpty)
        }
    }
}

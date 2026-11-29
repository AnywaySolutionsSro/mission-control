import Foundation
import MCProtocol
import MCSocket
import Synchronization
import Testing
@testable import MCHost

/// The far end of a `ClientWriter`: records what is written, and can stall like a socket
/// whose peer is not reading, or fail like one whose peer is gone.
final class WriteRecorder: Sendable {
    private struct State {
        var lines: [Data] = []
        var stalled = false
        var failing = false
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    var write: ClientWriter.Write {
        { [self] line in
            await withCheckedContinuation { continuation in
                let wait = state.withLock { state in
                    if state.stalled { state.waiting.append(continuation) }
                    return state.stalled
                }
                if !wait { continuation.resume() }
            }
            let failing = state.withLock { state in
                if !state.failing { state.lines.append(line) }
                return state.failing
            }
            if failing { throw SocketError.closed }
        }
    }

    var messages: [ServerMessage] {
        state.withLock { $0.lines }.map { try! LineCodec.decode(ServerMessage.self, from: $0) }
    }
    var bytes: Int { state.withLock { $0.lines.reduce(0) { $0 + $1.count } } }
    var stalledWrites: Int { state.withLock { $0.waiting.count } }

    func stall() { state.withLock { $0.stalled = true } }
    func fail() { state.withLock { $0.failing = true } }

    func release() {
        let waiting = state.withLock { state in
            state.stalled = false
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }
}

@Suite(.timeLimit(.minutes(1))) struct ClientWriterTests {
    private let recorder = WriteRecorder()
    private let clock = TestInstant()

    private func writer() -> (ClientWriter, Task<Void, Never>) {
        let clock = clock
        let writer = ClientWriter(write: recorder.write, now: { clock.now })
        return (writer, Task { await writer.run() })
    }

    private func chunk(_ id: String, bytes: Int = 1_000) -> ServerMessage {
        .artifactChunk(id: id, offset: 0, data: Data(repeating: 7, count: bytes), eof: false)
    }

    private func decision(_ seq: Int64) -> ServerMessage {
        .event(seq: seq, .sessionRemoved(id: "s\(seq)"))
    }

    @Test func messagesGoToTheirLanes() {
        #expect(decision(1).lane == .urgent)
        #expect(chunk("a").lane == .bulk)
        #expect(ServerMessage.projects([]).lane == .normal)
        #expect(ServerMessage.timeline(sessionId: "s", items: [], reset: true).lane == .normal)
        #expect(ServerMessage.error("x").lane == .normal)
        #expect(ServerMessage.pong(nonce: 1).lane == .normal)
        // What must not wait goes to the lane it is given, except events, which keep theirs.
        #expect(ServerMessage.error("x").pushLane(.interactive) == .interactive)
        #expect(ServerMessage.projects([]).pushLane(.push) == .push)
        #expect(decision(1).pushLane(.interactive) == .urgent)
    }

    /// A producer that must not wait never does: when its lane is full the client is cut
    /// off at once, even while the writer is stuck in a write, so nothing is silently missing.
    @Test func aPushThatFindsItsLaneFullCutsTheClientOff() async {
        let (writer, running) = writer()
        recorder.stall()
        #expect(await writer.push(.error("first"), lane: .interactive))
        #expect(await eventually { recorder.stalledWrites == 1 })
        for index in 1...OutboundScheduler.Lane.interactive.capacity {
            #expect(await writer.push(.error("e\(index)"), lane: .interactive))
        }
        #expect(await writer.push(.error("one too many"), lane: .interactive) == false)
        #expect(await writer.push(decision(1)) == false)
        #expect(await writer.send(.error("late")) == false)
        recorder.release()
        await running.value
        #expect(recorder.messages == [.error("first")])
    }

    @Test func aPushOverTheLineCapCutsTheClientOffToo() async {
        let (writer, running) = writer()
        let huge = ServerMessage.error(String(repeating: "x", count: LineCodec.maxLineBytes))
        #expect(await writer.push(huge, lane: .push) == false)
        await running.value
        #expect(await writer.offer(.error("late"), lane: .push) == false)
    }

    /// Audit finding 2: queue twenty chunks, then a decision and a ping. They are the next
    /// lines written after the chunk already on its way.
    @Test func aDecisionAndAPongOvertakeQueuedChunks() async {
        let (writer, running) = writer()
        recorder.stall()
        for index in 1...20 { #expect(await writer.send(chunk("c\(index)"))) }
        #expect(await eventually { recorder.stalledWrites == 1 })
        #expect(await writer.send(.projects([])))
        #expect(await writer.send(decision(9)))
        await writer.answerPing(4)
        recorder.release()
        #expect(await eventually { recorder.messages.count == 23 })
        #expect(Array(recorder.messages.prefix(4)) == [chunk("c1"), .pong(nonce: 4), decision(9), .projects([])])
        #expect(recorder.messages.last == chunk("c20"))
        await writer.close()
        await running.value
    }

    @Test func aSenderWaitsWhileItsLaneIsFullAndOffersAreRefused() async {
        let (writer, running) = writer()
        recorder.stall()
        #expect(await writer.send(.error("first")))
        #expect(await eventually { recorder.stalledWrites == 1 })
        for index in 1...OutboundScheduler.Lane.normal.capacity { #expect(await writer.send(.error("e\(index)"))) }
        #expect(await writer.offer(.error("no room")) == false)
        #expect(await writer.offer(decision(1)))
        let waiting = Task { await writer.send(.error("waited")) }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(recorder.messages.isEmpty)
        recorder.release()
        #expect(await waiting.value)
        #expect(await eventually { recorder.messages.last == .error("waited") })
        #expect(recorder.messages.count == OutboundScheduler.Lane.normal.capacity + 3)
        await writer.close()
        await running.value
    }

    @Test func closingReleasesWaitingSendersAndRefusesTheRest() async {
        let (writer, running) = writer()
        recorder.stall()
        for index in 0...OutboundScheduler.Lane.normal.capacity { #expect(await writer.send(.error("e\(index)"))) }
        let waiting = Task { await writer.send(.error("waited")) }
        try? await Task.sleep(for: .milliseconds(30))
        await writer.close()
        #expect(await waiting.value == false)
        #expect(await writer.send(.error("late")) == false)
        #expect(await writer.offer(.error("late")) == false)
        await writer.answerPing(1)
        await writer.finish(with: .error("late"))
        recorder.release()
        await running.value
        #expect(recorder.messages == [.error("e0")])
    }

    @Test func aMessageOverTheLineCapIsRefused() async {
        let (writer, running) = writer()
        let huge = ServerMessage.error(String(repeating: "x", count: LineCodec.maxLineBytes))
        #expect(await writer.send(huge) == false)
        #expect(await writer.offer(huge) == false)
        #expect(await writer.send(.error("ok")))
        #expect(await eventually { recorder.messages == [.error("ok")] })
        await writer.close()
        await running.value
    }

    @Test func aFailedWriteEndsTheWriter() async {
        let (writer, running) = writer()
        recorder.fail()
        #expect(await writer.send(.error("lost")))
        await running.value
        #expect(await writer.send(.error("late")) == false)
        #expect(recorder.messages.isEmpty)
    }

    @Test func finishingWritesTheLastWordAndNothingElse() async {
        let (writer, running) = writer()
        recorder.stall()
        #expect(await writer.send(.error("on its way")))
        #expect(await eventually { recorder.stalledWrites == 1 })
        #expect(await writer.send(.error("dropped")))
        await writer.finish(with: .error("invalid message"))
        await writer.finish(with: .error("twice"))
        #expect(await writer.send(.error("late")) == false)
        // Something else closing the writer now (a stream that ended) does not cut the last word.
        await writer.close()
        recorder.release()
        await running.value
        #expect(recorder.messages == [.error("on its way"), .error("invalid message")])
    }

    @Test func finishingWithoutALastWordJustEnds() async {
        let (writer, running) = writer()
        #expect(await writer.send(.error("written")))
        #expect(await eventually { recorder.messages.count == 1 })
        await writer.finish()
        await running.value
        #expect(recorder.messages == [.error("written")])
    }

    /// Flow control end to end on the writer: nothing beyond the window is written until
    /// the client's ping acknowledges what it received.
    @Test func anAcknowledgingClientIsNeverSentMoreThanItsWindow() async {
        let (writer, running) = writer()
        await writer.answerPing(LinkAck.nonce(received: 0, sequence: 1))
        #expect(await writer.windowBytes == FlowWindow.minimumBytes)
        let pong = recorder.bytes
        for index in 1...12 { #expect(await writer.send(chunk("c\(index)", bytes: 5_000))) }
        // Two chunks of about 6.7 KB as JSON fit the 16 KiB window; the third must wait.
        #expect(await eventually { recorder.messages.count == 3 })
        #expect(await writer.inFlight <= Int64(FlowWindow.minimumBytes))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(recorder.messages.count == 3)

        // The client acknowledges everything: the next lines go, and no more than a window.
        clock.advance(.milliseconds(300))
        await writer.answerPing(LinkAck.nonce(received: Int64(recorder.bytes - pong), sequence: 2))
        // The pong and the next two chunks: again no more than a window.
        #expect(await eventually { recorder.messages.count == 6 })
        #expect(await writer.inFlight <= Int64(FlowWindow.minimumBytes))
        // An older client's plain nonce acknowledges nothing and is answered all the same.
        await writer.answerPing(7)
        #expect(await eventually { recorder.messages.contains(.pong(nonce: 7)) })
        await writer.close()
        await running.value
    }

    @Test func anOlderClientIsNotHeldBack() async {
        let (writer, running) = writer()
        await writer.answerPing(1)
        #expect(await writer.windowBytes == nil)
        for index in 1...12 { #expect(await writer.send(chunk("c\(index)", bytes: 200_000))) }
        #expect(await eventually { recorder.messages.count == 13 })
        await writer.close()
        await running.value
    }
}

/// A clock a test moves by hand.
final class TestInstant: Sendable {
    private let instant = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { instant.withLock { $0 } }
    func advance(_ duration: Duration) { instant.withLock { $0 += duration } }
}

@Suite(.timeLimit(.minutes(1))) struct RequestLaneTests {
    /// Records what a lane handled, and can hold a request until released.
    final class Handled: Sendable {
        private struct State {
            var messages: [ClientMessage] = []
            var held: [CheckedContinuation<Void, Never>] = []
            var holding = false
        }

        private let state = Mutex(State())
        var messages: [ClientMessage] { state.withLock { $0.messages } }
        var held: Int { state.withLock { $0.held.count } }

        func hold() { state.withLock { $0.holding = true } }

        func release() {
            let held = state.withLock { state in
                state.holding = false
                defer { state.held = [] }
                return state.held
            }
            held.forEach { $0.resume() }
        }

        var handler: RequestLane.Handler {
            { [self] message in
                await withCheckedContinuation { continuation in
                    let wait = state.withLock { state in
                        state.messages.append(message)
                        if state.holding { state.held.append(continuation) }
                        return state.holding
                    }
                    if !wait { continuation.resume() }
                }
            }
        }
    }

    private func text(_ value: String) -> ClientMessage {
        .sendText(sessionId: "s", text: value)
    }

    @Test func requestsRunInOrderOneAtATime() async {
        let handled = Handled()
        let lane = RequestLane(handle: handled.handler)
        handled.hold()
        for value in ["a", "b", "c"] { #expect(await lane.submit(text(value))) }
        #expect(await eventually { handled.held == 1 })
        #expect(handled.messages == [text("a")])
        #expect(await lane.queued == 2)
        handled.release()
        #expect(await eventually { handled.messages.count == 3 })
        #expect(handled.messages == ["a", "b", "c"].map(text))
        await lane.shutdown()
    }

    /// The read loop hands requests over and must never wait: a full lane refuses at once.
    @Test func aFullLaneRefusesWithoutWaiting() async {
        let handled = Handled()
        let lane = RequestLane(capacity: 0, handle: handled.handler)
        handled.hold()
        #expect(await lane.submit(text("running")))
        #expect(await eventually { handled.held == 1 })
        #expect(await lane.submit(text("queued")))
        #expect(await lane.submit(text("refused")) == false)
        #expect(await lane.queued == 1)
        handled.release()
        #expect(await eventually { handled.messages.count == 2 })
        #expect(await lane.submit(text("room again")))
        #expect(await eventually { handled.messages.count == 3 })
        await lane.shutdown()
    }

    @Test func shutdownDropsWhatIsQueuedAndWaitsForTheRunningRequest() async {
        let handled = Handled()
        let lane = RequestLane(capacity: 1, handle: handled.handler)
        handled.hold()
        #expect(await lane.submit(text("running")))
        #expect(await eventually { handled.held == 1 })
        #expect(await lane.submit(text("dropped")))
        let ended = Task { await lane.shutdown() }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(handled.held == 1)
        handled.release()
        await ended.value
        // Nothing to refuse once the connection is over: the request is just dropped.
        #expect(await lane.submit(text("late")))
        #expect(handled.messages == [text("running")])
        await lane.shutdown()
    }

    @Test func aRequestHandledNowSkipsTheQueue() async {
        let handled = Handled()
        let lane = RequestLane(handle: handled.handler)
        await lane.handleNow(text("now"))
        #expect(handled.messages == [text("now")])
        #expect(RequestLane.defaultCapacity == 32)
    }

    /// Audit finding 2: a decision or an interrupt sent after a slow request is handled
    /// while that request is still running.
    @Test func aSlowRequestNeverHoldsUpAnInteractiveOne() async {
        let handled = Handled()
        let kinds = Mutex<[Bool]>([])
        let lanes = RequestLanes(capacity: 1) { message, isInteractive in
            kinds.withLock { $0.append(isInteractive) }
            await handled.handler(message)
        }
        handled.hold()
        let slow = ClientMessage.gitStatus(target: .session(id: "s"))
        #expect(await lanes.submit(slow))
        #expect(await eventually { handled.held == 1 })
        #expect(await lanes.submit(.interrupt(sessionId: "s")))
        #expect(await eventually { handled.held == 2 })
        #expect(handled.messages == [slow, .interrupt(sessionId: "s")])
        #expect(kinds.withLock { $0 } == [false, true])
        // Each lane has its own bound: a full slow lane does not refuse an interactive request.
        #expect(await lanes.submit(slow))
        #expect(await lanes.submit(slow) == false)
        #expect(await lanes.submit(.interrupt(sessionId: "s")))
        handled.release()
        await lanes.shutdown()
    }

    @Test func slowRequestsAreTheLongAndTheLargeOnes() {
        let slow: [ClientMessage] = [
            .gitStatus(target: .session(id: "s")), .confirmGitAction(token: UUID()),
            .listChanges(sessionId: "s", base: .head), .fileDiff(sessionId: "s", path: "a", base: .head),
            .readFile(sessionId: "s", path: "a", startLine: 1), .listArtifacts(sessionId: "s"),
            .readArtifactChunk(sessionId: "s", artifactId: "a", offset: 0, length: 1),
            .readDownloadChunk(downloadId: UUID(), offset: 0, length: 1), .releaseArtifactDownload(downloadId: UUID()),
            .pinArtifact(sessionId: "s", relativePath: "a"), .unpinArtifact(sessionId: "s", relativePath: "a"),
            .beginAttachment(uploadId: UUID(), sessionId: "s", name: "a", sizeBytes: 1, sha256: ""),
            .attachmentChunk(uploadId: UUID(), index: 0, data: Data()), .endAttachment(uploadId: UUID()),
            .cancelAttachment(uploadId: UUID()), .scanLeftovers, .cleanUpLeftovers(ids: []),
            .fetchProjectLogo(projectPath: "p"), .findProjectLogos(projectPath: "p"), .setProjectLogo(projectPath: "p"),
            .listProjects, .listConversations(projectPath: "p"), .listProjectSources, .browseDirectory(path: "/"),
            .previewProjectSource(path: "/"), .removeProjectSource(path: "/"),
        ]
        #expect(slow.filter { !$0.isSlowRequest }.isEmpty)
        let interactive: [ClientMessage] = [
            .decide(id: UUID(), verdict: .allow, message: nil), .interrupt(sessionId: "s"), .sendText(sessionId: "s", text: "t"),
            .sendNow(sessionId: "s", text: "t"), .answerQuestion(id: UUID(), answers: nil), .watchTimeline(sessionId: "s", after: nil),
            .ping(nonce: 1), .listAgents, .watchPorts(sessionId: "s"), .prepareArtifactDownload(sessionId: "s", artifactId: "a"),
        ]
        #expect(interactive.filter { $0.isSlowRequest }.isEmpty)
    }
}

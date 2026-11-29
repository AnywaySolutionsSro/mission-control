import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// R1 security review, G7-1: reading a file for the viewer must never hold the engine's
/// actor, and never wait on a volume outside the session's folder.
@Suite struct ReviewReadSafetyTests {
    /// Blocks until released, like a read on a dead network mount.
    final class Stuck: Sendable {
        private let gate = DispatchSemaphore(value: 0)
        func wait() { gate.wait() }
        func release() { gate.signal() }
    }

    // MARK: The queue

    @Test func workReturnsItsResultOffTheCaller() async {
        let reads = BlockingReads(label: "test.reads.ok")
        #expect(await reads.run { 6 * 7 } == 42)
        #expect(await reads.run { Thread.isMainThread } == false)
        #expect(reads.waitingCount == 0)
    }

    @Test func aStuckReadAnswersAfterTheDeadlineAndHoldsOnlyItsOwnQueue() async {
        let reads = BlockingReads(label: "test.reads.stuck", timeout: .milliseconds(50), maxWaiting: 2)
        let stuck = Stuck()
        // The read is still stuck when this returns: it was the deadline that answered.
        #expect(await reads.run { stuck.wait(); return 1 } == nil)
        // The job behind it cannot run, and times out too; a third is refused.
        #expect(reads.waitingCount == 1)
        #expect(await reads.run { 2 } == nil)
        #expect(reads.waitingCount == 2)
        #expect(await reads.run { 3 } == nil)
        // Once the volume answers, the queue drains and works again.
        stuck.release()
        #expect(await eventually { reads.waitingCount == 0 })
        #expect(await reads.run { 4 } == 4)
    }

    /// "At once" by order, not by a stopwatch: on a queue whose deadline is an hour away,
    /// the job over the limit is refused while the two before it are still waiting.
    @Test(.timeLimit(.minutes(15))) func aFullQueueRefusesWithoutWaitingForTheDeadline() async {
        let reads = BlockingReads(label: "test.reads.full", timeout: .seconds(3_600), maxWaiting: 2)
        let stuck = Stuck()
        let first = Task { await reads.run { stuck.wait(); return 1 } }
        #expect(await eventually { reads.waitingCount == 1 })
        let second = Task { await reads.run { 2 } }
        #expect(await eventually { reads.waitingCount == 2 })
        #expect(await reads.run { 3 } == nil)
        // Neither was given up on meanwhile: both finish once the volume answers.
        #expect(reads.waitingCount == 2)
        stuck.release()
        #expect(await first.value == 1)
        #expect(await second.value == 2)
    }

    // MARK: The engine

    @Test func theEngineAnswersApprovalsWhileAFileReadIsStuck() async throws {
        try await withHarness { h in
            try h.addSession()
            try Data("# Title\n".utf8).write(to: URL(fileURLWithPath: h.projectPath + "/b.md"))
            let reads = BlockingReads(label: "test.reads.engine", timeout: .milliseconds(100))
            await h.engine.setReviewReads(reads)
            let read = ClientMessage.readFile(sessionId: "s-1", path: "b.md", startLine: 3)
            #expect(await h.engine.handle(.readFile(sessionId: "s-1", path: "b.md", startLine: 1)) == [.fileChunk(FileChunk(
                sessionId: "s-1", path: "b.md", startLine: 1, lines: ["# Title"], totalLines: 1, byteSize: 8))])

            // A read hangs on the queue. The viewer's request waits for it off the actor...
            let stuck = Stuck()
            let hanging = Task { await reads.run { stuck.wait() } != nil }
            #expect(await eventually { reads.waitingCount == 1 })
            let waiting = Task { await h.engine.handle(read) }
            #expect(await eventually { reads.waitingCount == 2 })
            // ...so the engine still takes a permission request and the user's decision.
            let recorder = StreamRecorder(await h.engine.subscribe(from: nil))
            defer { recorder.cancel() }
            let (agent, record) = try await pendingRequest(h, recorder)
            #expect(await h.engine.handle(.decide(id: record.id, verdict: .deny, message: nil)) == [])
            #expect(await agent.value.verdict == .deny)
            #expect(await h.engine.handle(.ping(nonce: 7)) == [.pong(nonce: 7)])
            // The viewer is told, within the deadline, instead of waiting for the volume.
            #expect(await waiting.value == [.fileChunk(FileChunk(
                sessionId: "s-1", path: "b.md", startLine: 3, lines: [], totalLines: 0, byteSize: 0,
                refusal: HostEngine.readTimedOut))])
            stuck.release()
            _ = await hanging.value
        }
    }

    // MARK: Links out of the folder

    @Test func aLinkOntoAnotherVolumeIsRefusedWithoutBeingFollowed() throws {
        let tree = try ReviewFileReaderTests.Tree()
        defer { tree.remove() }
        try tree.write("notes/real.md", Data("ok\n".utf8))
        // Nothing exists at the targets: only reading the link itself can refuse them.
        try tree.link("notes.md", to: "/nonexistent-volume-\(UUID().uuidString)/x")
        try tree.link("docs", to: "/nonexistent-volume-\(UUID().uuidString)")
        try tree.link("up", to: "../..")
        try tree.link("inside", to: "notes/real.md")
        for path in ["notes.md", "docs/readme.md", "up/etc/hosts"] {
            #expect(tree.read(path) == .refused(ReviewFileReader.outside, byteSize: 0), "\(path)")
        }
        #expect(tree.read("inside") == .text(lines: ["ok"], byteSize: 3))
        #expect(tree.read("missing.md") == .refused(ReviewFileReader.notFound, byteSize: 0))
        let gone = ReviewFileReader(home: tree.home.path)
            .read(root: tree.base.appendingPathComponent("no-such-root"), path: "a.md")
        #expect(gone == .refused(ReviewFileReader.notFound, byteSize: 0))
    }

    @Test func linkWalksAreBounded() throws {
        let tree = try ReviewFileReaderTests.Tree()
        defer { tree.remove() }
        try tree.write("target.md", Data("ok\n".utf8))
        // A chain longer than the limit, and a loop.
        try tree.link("hop-0", to: "target.md")
        for index in 1...(PathGuard.maxLinks + 1) { try tree.link("hop-\(index)", to: "hop-\(index - 1)") }
        try tree.link("loop-a", to: "loop-b")
        try tree.link("loop-b", to: "loop-a")
        let root = try #require(ReviewFileReader.realPath(tree.root.path))
        #expect(PathGuard.staysInside(root: root, relative: "hop-\(PathGuard.maxLinks - 1)"))
        #expect(!PathGuard.staysInside(root: root, relative: "hop-\(PathGuard.maxLinks)"))
        #expect(!PathGuard.staysInside(root: root, relative: "loop-a"))
        #expect(PathGuard.staysInside(root: root, relative: "./a/../target.md"))
        #expect(!PathGuard.staysInside(root: root, relative: "a/../../x"))
        #expect(PathGuard.link(at: root + "/hop-0") == "target.md")
        #expect(PathGuard.link(at: root + "/target.md") == nil)
    }
}

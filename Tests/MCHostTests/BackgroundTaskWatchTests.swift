import Foundation
import MCProtocol
import Testing
@testable import MCHost

@Suite struct BackgroundTaskWatchTests {
    typealias L = BackgroundLines

    private func session(_ dir: TranscriptDir, status: SessionStatus = .idle) -> SessionInfo {
        SessionInfo(id: dir.sessionId, name: "s", projectPath: "/tmp/demo", status: status, lastActivity: Date(), task: nil)
    }

    private func watch(_ dir: TranscriptDir, budget: Int = BackgroundTaskWatch.defaultReadBudget) -> BackgroundTaskWatch {
        let transcript = dir.transcript
        return BackgroundTaskWatch(root: dir.root, locate: { _ in transcript }, readBudget: budget)
    }

    private func append(_ dir: TranscriptDir, _ lines: Substring...) throws {
        try dir.append(lines.map { String($0) + "\n" }.joined())
    }

    @Test func followsATaskFromStartToEnd() async throws {
        let dir = try TranscriptDir()
        defer { dir.cleanup() }
        let watch = watch(dir)
        #expect(await watch.refresh(session(dir), reportedPath: nil) == nil)
        try append(dir, L.bash("toolu_1", command: "gh run watch 1"), L.shellStarted("toolu_1", task: "b1"))
        #expect(await watch.refresh(session(dir), reportedPath: nil)?.map(\.id) == ["b1"])
        #expect(await watch.refresh(session(dir), reportedPath: nil)?.map(\.id) == ["b1"])
        try append(dir, L.notification(task: "b1"))
        #expect(await watch.refresh(session(dir), reportedPath: nil) == nil)
    }

    @Test func theReportedTranscriptIsPreferredWhenValid() async throws {
        let dir = try TranscriptDir()
        defer { dir.cleanup() }
        let other = dir.project.appendingPathComponent(UUID().uuidString.lowercased() + ".jsonl")
        try dir.append(L.bash("toolu_1", command: "x") + "\n" + L.shellStarted("toolu_1", task: "b9") + "\n", to: other)
        let watch = watch(dir)
        #expect(await watch.refresh(session(dir), reportedPath: other.path)?.map(\.id) == ["b9"])
        // A path outside the root is never read: the located transcript is used instead.
        #expect(await watch.refresh(session(dir), reportedPath: "/etc/passwd") == nil)
    }

    @Test func noTranscriptMeansNone() async throws {
        let dir = try TranscriptDir()
        defer { dir.cleanup() }
        let watch = BackgroundTaskWatch(root: dir.root, locate: { _ in nil })
        #expect(await watch.refresh(session(dir), reportedPath: nil) == nil)
        let outside = BackgroundTaskWatch(root: dir.root, locate: { _ in URL(fileURLWithPath: "/tmp/x.jsonl") })
        #expect(await outside.refresh(session(dir), reportedPath: nil) == nil)
        await watch.restart(session(dir), reportedPath: nil)
        #expect(await watch.trackedCount == 0)
    }

    @Test func whileCatchingUpTheCountIsUnknown() async throws {
        let dir = try TranscriptDir()
        defer { dir.cleanup() }
        try append(dir, L.bash("toolu_1", command: "x"), L.shellStarted("toolu_1", task: "b1"))
        let watch = watch(dir, budget: 64)
        var reads = 0
        var tasks: [BackgroundTaskInfo]?
        repeat {
            tasks = await watch.refresh(session(dir), reportedPath: nil)
            reads += 1
        } while tasks == nil && reads < 100
        #expect(reads > 1)
        #expect(tasks?.map(\.id) == ["b1"])
    }

    @Test func aRestartForgetsTasksAndSkipsWhatWasWritten() async throws {
        let dir = try TranscriptDir()
        defer { dir.cleanup() }
        let watch = watch(dir)
        try append(dir, L.bash("toolu_1", command: "x"), L.shellStarted("toolu_1", task: "b1"))
        #expect(await watch.refresh(session(dir), reportedPath: nil)?.count == 1)
        // A resumed process: its earlier shells are gone, and the old lines must not count.
        await watch.restart(session(dir), reportedPath: nil)
        try append(dir, L.bash("toolu_2", command: "y"))
        #expect(await watch.refresh(session(dir), reportedPath: nil) == nil)
        try append(dir, L.shellStarted("toolu_2", task: "b2"))
        #expect(await watch.refresh(session(dir), reportedPath: nil)?.map(\.id) == ["b2"])
    }

    @Test func aReplacedTranscriptStartsOver() async throws {
        let dir = try TranscriptDir()
        defer { dir.cleanup() }
        let watch = watch(dir)
        try append(dir, L.bash("toolu_1", command: "x"), L.shellStarted("toolu_1", task: "b1"))
        #expect(await watch.refresh(session(dir), reportedPath: nil)?.count == 1)
        try FileManager.default.removeItem(at: dir.transcript)
        try append(dir, L.json(["type": "user", "message": ["content": "hi"]]))
        #expect(await watch.refresh(session(dir), reportedPath: nil) == nil)
    }

    @Test func forgettingDropsTheSession() async throws {
        let dir = try TranscriptDir()
        defer { dir.cleanup() }
        let watch = watch(dir)
        try append(dir, L.bash("toolu_1", command: "x"), L.shellStarted("toolu_1", task: "b1"))
        #expect(await watch.refresh(session(dir), reportedPath: nil)?.count == 1)
        await watch.forget(dir.sessionId)
        #expect(await watch.trackedCount == 0)
    }

    @Test func theStandardWatchReadsUnderTheHomesProjects() async {
        let watch = BackgroundTaskWatch.claude(home: "/nonexistent-home")
        let session = SessionInfo(
            id: UUID().uuidString, name: "s", projectPath: "/tmp/demo", status: .idle, lastActivity: Date(), task: nil)
        #expect(await watch.refresh(session, reportedPath: nil) == nil)
        #expect(watch.root.path == "/nonexistent-home/.claude/projects")
    }
}

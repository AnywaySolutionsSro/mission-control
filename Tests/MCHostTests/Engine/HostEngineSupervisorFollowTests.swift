import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// What the engine answers the follow tools: the held timeline's tool calls, the review-opened
/// record, git without GitHub and the working sessions' spans. Nothing runs a check, starts
/// `gh` or reaches an agent.
@Suite struct HostEngineSupervisorFollowTests {
    private func stored(_ h: EngineHarness, _ id: String, status: SessionStatus = .idle, minutesAgo: Double = 0) throws {
        try h.store.upsert(SessionInfo(
            id: id, name: "demo-" + id, projectPath: h.projectPath, status: status,
            lastActivity: h.clock.now.addingTimeInterval(-minutesAgo * 60), task: nil, agent: .claude, drive: .structured))
    }

    private func item(_ id: String, minutesAgo: Double, _ h: EngineHarness, _ kind: TimelineItem.Kind? = nil) -> TimelineItem {
        TimelineItem(
            id: id, at: h.clock.now.addingTimeInterval(-minutesAgo * 60),
            kind: kind ?? .toolCall(ToolCall(toolUseId: id, name: "Bash", summary: "swift test", status: .succeeded)))
    }

    @Test(.timeLimit(.minutes(1))) func aSessionsWorkIsItsHeldToolCallsAndWhenItsReviewWasOpened() async throws {
        let h = try await EngineHarness(scripts: [:])
        defer { h.cleanup() }
        try stored(h, "s1")
        #expect(await h.engine.supervisorSessionWork(sessionId: "s1") == SupervisorSessionWork(calls: [], reviewOpenedAt: nil))
        await h.timeline?.ingest(sessionId: "s1", items: [
            item("c1", minutesAgo: 3, h), item("m1", minutesAgo: 2, h, .assistantText(text: "done")), item("c2", minutesAgo: 1, h),
        ], reset: false)
        // The supervisor's own review read is not the user opening the review.
        _ = await h.engine.supervisorFileDiff(sessionId: "s1", path: "a.swift", base: .head)
        #expect(await h.engine.supervisorSessionWork(sessionId: "s1")?.reviewOpenedAt == nil)
        // A client asking for a file's diff is: the review shows its first file when it opens.
        _ = await h.engine.handle(.listChanges(sessionId: "s1", base: .head))
        #expect(await h.engine.supervisorSessionWork(sessionId: "s1")?.reviewOpenedAt == nil)
        _ = await h.engine.handle(.fileDiff(sessionId: "s1", path: "a.swift", base: .head))
        let work = try #require(await h.engine.supervisorSessionWork(sessionId: "s1"))
        #expect(work.calls.map(\.id) == ["c1", "c2"] && work.reviewOpenedAt == h.clock.now)
        // Removing the session forgets the record.
        let session = try #require(try h.store.sessions().first { $0.id == "s1" })
        try await h.engine.remove(session)
        #expect(h.engine.reviewOpenings.date(for: "s1") == nil)
        // Unknown sessions: nothing is read, nothing recorded.
        _ = await h.engine.handle(.fileDiff(sessionId: "nope", path: "a.swift", base: .head))
        #expect(await h.engine.supervisorSessionWork(sessionId: "nope") == nil)
        #expect(!FileManager.default.fileExists(atPath: h.engine.reviewOpenings.directory.appendingPathComponent("nope").path))
        #expect(h.recorder.specs.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aReviewOpeningThatCannotBeRecordedIsLogged() async throws {
        let logs = GitLog()
        let h = try EngineHarness(log: logs.append)
        defer { h.cleanup() }
        try stored(h, "s1")
        // A file where the folder should be.
        try Data().write(to: h.engine.reviewOpenings.directory)
        await h.engine.noteReviewOpened("s1")
        #expect(logs.lines.contains { $0.contains("could not record that the review of session s1 was opened") })
    }

    @Test(.timeLimit(.minutes(1))) func theReviewOpenedRecordRefusesWhatItCannotKeep() throws {
        let root = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-ro-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ReviewOpenedStore(directory: root)
        let date = Date(timeIntervalSince1970: 1_800_000_000.25)
        #expect(store.record(date, for: "s-1") && store.date(for: "s-1") == date)
        #expect(!store.record(date, for: "../x") && store.date(for: "../x") == nil)
        #expect(!store.record(Date(timeIntervalSince1970: .nan), for: "s-2"))
        #expect(!store.record(Date(timeIntervalSince1970: 1e300), for: "s-2"))
        try Data("soon".utf8).write(to: root.appendingPathComponent("bad"))
        try Data(String(repeating: "1", count: 40).utf8).write(to: root.appendingPathComponent("long"))
        #expect(store.date(for: "bad") == nil && store.date(for: "long") == nil && store.date(for: "missing") == nil)
        // An id that is not a file's name removes nothing.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("a"), withIntermediateDirectories: true)
        try Data("1".utf8).write(to: root.appendingPathComponent("a/b"))
        store.remove("a/b")
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("a/b").path))
    }

    @Test(.timeLimit(.minutes(1))) func anOpeningOfASessionTheStoreDoesNotHoldIsNotRecorded() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        await h.engine.noteReviewOpened("nope")
        #expect(h.engine.reviewOpenings.date(for: "nope") == nil)
        try stored(h, "s1")
        try h.store.rawDatabase.execute("ALTER TABLE sessions RENAME TO gone")
        await h.engine.noteReviewOpened("s1")
        #expect(h.engine.reviewOpenings.date(for: "s1") == nil)
    }

    @Test(.timeLimit(.minutes(1))) func readinessMakesNoGitHubCall() async throws {
        let processes = RecordingRunner { GitPreflight.answer($0) ?? .ok() }
        let gh = "/opt/homebrew/bin/gh"
        let h = try EngineHarness(timeline: DriveScripts.timeline(), git: { root in
            GitService(
                hostRoot: root,
                tools: GitTools(git: GitTools.systemGit, gh: URL(fileURLWithPath: gh), installs: GitInstalls(known: [GitInstall.fake()])),
                reader: processes, writer: NoProcessRunner())
        })
        defer { h.cleanup() }
        try stored(h, "s1")
        let info = try #require(await h.engine.supervisorSessionGit(sessionId: "s1"))
        #expect(info.target == .session(id: "s1") && info.github == .unknown && info.pullRequest == nil)
        // git ran (sandboxed), gh never did.
        #expect(!processes.calls.isEmpty)
        #expect(processes.calls.allSatisfy { !$0.contains(gh) && !$0.contains("pr") })
        #expect(await h.engine.supervisorSessionGit(sessionId: "nope") == nil)
        let before = processes.calls.count
        // `gitStatus`, the panel's read, does ask GitHub: the difference is real.
        _ = await h.engine.handle(.gitStatus(target: .session(id: "s1")))
        #expect(processes.calls.dropFirst(before).contains { $0.contains(gh) })
    }

    @Test(.timeLimit(.minutes(1))) func workingSessionsHaveTheirSpans() async throws {
        let h = try await EngineHarness(scripts: [:])
        defer { h.cleanup() }
        try stored(h, "held", status: .working, minutesAgo: 50)
        try stored(h, "cold", status: .working, minutesAgo: 40)
        try stored(h, "idle", status: .idle, minutesAgo: 90)
        await h.timeline?.ingest(sessionId: "held", items: [
            item("u0", minutesAgo: 60, h, .userMessage(text: "first")), item("u1", minutesAgo: 45, h, .userMessage(text: "go")),
            item("c1", minutesAgo: 12, h),
        ], reset: false)
        let now = h.clock.now
        let pending = try h.pendingDecision(for: "held")
        let facts = await h.engine.supervisorAttentionFacts()
        #expect(facts.pendingDecisions == [pending.id])
        #expect(facts.now == now && Set(facts.working.keys) == ["held", "cold"])
        #expect(facts.working["held"] == SupervisorWorkingSpan(since: now.addingTimeInterval(-45 * 60), lastItem: now.addingTimeInterval(-12 * 60)))
        #expect(facts.working["cold"] == SupervisorWorkingSpan(since: now.addingTimeInterval(-40 * 60), lastItem: now.addingTimeInterval(-40 * 60)))
        try h.store.rawDatabase.execute("DROP TABLE sessions")
        let broken = await h.engine.supervisorAttentionFacts()
        #expect(broken.working.isEmpty && broken.pendingDecisions == [pending.id])
        try h.store.rawDatabase.execute("DROP TABLE decisions")
        #expect(await h.engine.supervisorAttentionFacts().pendingDecisions == nil)
        #expect(h.recorder.specs.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aSpanFallsBackToTheFirstItemAndTheLastActivity() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let session = SessionInfo(
            id: "s", name: "s", projectPath: "/p", status: .working, lastActivity: base.addingTimeInterval(600), task: nil, agent: .claude)
        let calls = [
            TimelineItem(id: "a", at: base, kind: .notice(text: "resumed")),
            TimelineItem(id: "b", at: base.addingTimeInterval(60), kind: .notice(text: "x")),
        ]
        // No user message: the first item; the last activity is newer than the items.
        #expect(HostEngine.workingSpan(session, items: calls) == SupervisorWorkingSpan(since: base, lastItem: base.addingTimeInterval(600)))
        #expect(HostEngine.workingSpan(session, items: []) == SupervisorWorkingSpan(
            since: base.addingTimeInterval(600), lastItem: base.addingTimeInterval(600)))
    }

    @Test(.timeLimit(.minutes(1))) func theAppAccessReadsThroughTheEngineAndNothingWithoutOne() async throws {
        let h = try await EngineHarness(scripts: [:])
        defer { h.cleanup() }
        try stored(h, "s1", status: .working)
        let engine = h.engine
        let access = SupervisorAppAccess.reading({ engine }, studio: .none)
        #expect(await access.sessionWork("s1") == SupervisorSessionWork(calls: [], reviewOpenedAt: nil))
        #expect(await access.sessionGit("s1")?.problem != nil)
        let facts = await access.attentionFacts()
        #expect(facts.now == h.clock.now && facts.working.keys.contains("s1"))
        let gone = SupervisorAppAccess.reading({ nil }, studio: .none)
        let goneWork = await gone.sessionWork("s1")
        let goneGit = await gone.sessionGit("s1")
        #expect(goneWork == nil && goneGit == nil)
        #expect(await gone.attentionFacts().working.isEmpty)
        let plain = SupervisorAppAccess()
        let plainWork = await plain.sessionWork("s1")
        let plainGit = await plain.sessionGit("s1")
        #expect(plainWork == nil && plainGit == nil)
        #expect(await plain.attentionFacts().working.isEmpty)
    }
}

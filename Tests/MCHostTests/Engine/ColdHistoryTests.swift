import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A temporary home with a Claude transcript and a Codex rollout in it, made from the
/// repository's synthetic fixtures. Nothing under the real home is named.
private struct ColdHome {
    static let claudeConversation = "99999999-9999-4999-8999-999999999999"
    static let codexThread = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"

    let home: String
    let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures")

    init(under base: URL) throws {
        home = base.appendingPathComponent("agent-home").path
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    }

    /// Claude's transcript of `claudeConversation`, as started in `cwd`.
    func saveClaude(cwd: String) throws {
        let path = try #require(ClaudeTranscriptPath.resolve(cwd: cwd, sessionId: Self.claudeConversation, home: home))
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("claude-transcript-normal.jsonl"), to: path)
    }

    /// Codex's rollout of `thread`, in the day folder `day` (`yyyy/mm/dd`).
    @discardableResult
    func saveCodex(thread: String = ColdHome.codexThread, day: String = "2026/11/28", stamp: String = "10-00-00") throws -> URL {
        let folder = URL(fileURLWithPath: home).appendingPathComponent(".codex/sessions/" + day)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("rollout-2026-11-28T\(stamp)-\(thread).jsonl")
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("codex-rollout-normal.jsonl"), to: file)
        return file
    }

    var codexRoot: URL { CodexRolloutPath.allowedRoot(home: home) }
}

private func cold(_ id: String, _ status: SessionStatus, agent: AgentKind) -> SessionInfo {
    SessionInfo(
        id: id, name: "demo-" + id, projectPath: "/replaced", status: status, lastActivity: Date(timeIntervalSince1970: 1_800_000_000),
        task: nil, agent: agent, drive: .structured)
}

@Suite struct ColdHistoryTests {
    private func base() throws -> URL {
        let url = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-cold-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aCodexRolloutIsFoundByItsThreadIdAndReadOnce() throws {
        let base = try base()
        defer { try? FileManager.default.removeItem(at: base) }
        let home = try ColdHome(under: base)
        try home.saveCodex()
        // An older copy of the same thread in an earlier folder is not the one read.
        try home.saveCodex(day: "2025/01/02", stamp: "09-00-00")
        let found = try #require(ColdHistory.rollout(of: ColdHome.codexThread.uppercased(), root: home.codexRoot))
        #expect(found.path.contains("/2026/11/28/"))
        let items = ColdHistory.read(agent: .codex, conversationId: ColdHome.codexThread, cwd: "/anywhere", home: home.home)
        #expect(!items.isEmpty)
        #expect(Set(items.map(\.id)).count == items.count)
        #expect(items.contains { if case .userMessage = $0.kind { true } else { false } })
        // The same rollout through the rollout parser, each id once with what it last was.
        var parser = CodexRolloutParser()
        let lines = try String(contentsOf: found, encoding: .utf8).split(separator: "\n")
        #expect(items == TranscriptFixtures.timeline(lines.flatMap { parser.consume(line: $0) }))
    }

    @Test func whatIsNotThereOrNotAThreadIsAnEmptyConversation() throws {
        let base = try base()
        defer { try? FileManager.default.removeItem(at: base) }
        let home = try ColdHome(under: base)
        try home.saveCodex()
        #expect(ColdHistory.rollout(of: "../../etc/passwd", root: home.codexRoot) == nil)
        #expect(ColdHistory.rollout(of: "", root: home.codexRoot) == nil)
        #expect(ColdHistory.rollout(of: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", root: home.codexRoot) == nil)
        #expect(ColdHistory.read(agent: .codex, conversationId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", cwd: "/", home: home.home).isEmpty)
        #expect(ColdHistory.read(agent: .unknown, conversationId: ColdHome.codexThread, cwd: "/", home: home.home).isEmpty)
        #expect(ColdHistory.read(agent: .claude, conversationId: ColdHome.claudeConversation, cwd: "/nowhere", home: home.home).isEmpty)
        // A planted link in place of the rollout is not followed.
        let other = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
        let folder = home.codexRoot.appendingPathComponent("2026/11/28")
        symlink("/etc/hosts", folder.appendingPathComponent("rollout-2026-11-28T11-00-00-\(other).jsonl").path)
        #expect(ColdHistory.rollout(of: other, root: home.codexRoot) == nil)
        #expect(ColdHistory.codex(threadId: other, root: home.codexRoot).isEmpty)
        // Folders that are not year, month or day are not looked into, and the search is bounded.
        try home.saveCodex(thread: other, day: "2026/11/notaday")
        #expect(ColdHistory.rollout(of: other, root: home.codexRoot) == nil)
        #expect(ColdHistory.rollout(of: ColdHome.codexThread, root: home.codexRoot, maxFolders: 0) == nil)
        // A home where Codex never ran has no folder to look into.
        let empty = URL(fileURLWithPath: home.home).appendingPathComponent("nothing-here")
        #expect(ColdHistory.rollout(of: ColdHome.codexThread, root: empty) == nil)
    }

    @Test func aRolloutThatCannotBeReadIsAnEmptyConversation() throws {
        let base = try base()
        defer { try? FileManager.default.removeItem(at: base) }
        let home = try ColdHome(under: base)
        let file = try home.saveCodex()
        chmod(file.path, 0o000)
        defer { chmod(file.path, 0o600) }
        #expect(ColdHistory.codex(threadId: ColdHome.codexThread, root: home.codexRoot).isEmpty)
    }

    // MARK: In the engine

    /// After a restart an idle Codex session, and a Claude session bound to a conversation
    /// that is not its own id, show their conversation when a client watches them.
    @Test func coldSessionsShowTheirConversationAfterARestart() async throws {
        let base = try base()
        defer { try? FileManager.default.removeItem(at: base) }
        let home = try ColdHome(under: base)
        let h = try await EngineHarness(
            restoring: [cold("claude-1", .idle, agent: .claude), cold("codex-1", .idle, agent: .codex), cold("bare", .idle, agent: .claude)],
            cause: .clean, home: home.home
        ) { h in
            try h.store.setConversation(ColdHome.claudeConversation, sessionId: "claude-1")
            try h.store.setConversation(ColdHome.codexThread, sessionId: "codex-1")
            try home.saveClaude(cwd: h.project)
            try home.saveCodex()
        }
        defer { h.cleanup() }
        // Nothing is read at start for a session that was not mid-turn.
        #expect(await h.timelineIds("claude-1").isEmpty)
        let (claude, codex, bare) = (TimelineRecorder(), TimelineRecorder(), TimelineRecorder())
        #expect(await h.engine.watchTimeline(sessionId: "claude-1", after: nil, client: claude.client) == [])
        #expect(await h.engine.watchTimeline(sessionId: "codex-1", after: nil, client: codex.client) == [])
        #expect(await h.engine.watchTimeline(sessionId: "bare", after: nil, client: bare.client) == [])
        let expected = try TranscriptFixtures.history("normal").map(\.id)
        #expect(claude.batches.flatMap(\.ids) == expected)
        #expect(!codex.batches.flatMap(\.ids).isEmpty)
        // A session with no conversation yet has none to show, and nothing was started for any.
        #expect(bare.batches.flatMap(\.ids).isEmpty)
        #expect(h.recorder.specs.isEmpty)
        // Looked for once per run: a second watch reads nothing again and shows the same.
        try FileManager.default.removeItem(atPath: home.home)
        #expect(await h.timelineIds("claude-1") == expected)
    }

    @Test func anInterruptedSessionKeepsItsConversationAboveTheNotice() async throws {
        let base = try base()
        defer { try? FileManager.default.removeItem(at: base) }
        let home = try ColdHome(under: base)
        let stub = StubAgent()
        stub.past = [TimelineItem(id: "from-the-driver", at: Date(timeIntervalSince1970: 1), kind: .userMessage(text: "x"))]
        let h = try await EngineHarness(
            restoring: [cold("claude-1", .working, agent: .claude), cold("gone", .working, agent: .claude)],
            cause: .hostCrash, drivers: StubDrivers([stub]).drivers, home: home.home
        ) { h in
            try h.store.setConversation(ColdHome.claudeConversation, sessionId: "claude-1")
            try h.store.setConversation("dddddddd-dddd-4ddd-8ddd-dddddddddddd", sessionId: "gone")
            try home.saveClaude(cwd: h.project)
        }
        defer { h.cleanup() }
        let expected = try TranscriptFixtures.history("normal").map(\.id)
        #expect(await h.timelineIds("claude-1") == expected + [LiveTimeline.noticePrefix + "1"])
        // A conversation that left nothing on disk still gets its notice.
        #expect(await h.timelineIds("gone") == [LiveTimeline.noticePrefix + "1"])
        // The resume keeps what is shown: the conversation is not read a second time.
        #expect(await h.engine.handle(.resumeSession(sessionId: "claude-1")) == [])
        #expect(stub.calls.histories == 0)
        #expect(await h.timelineIds("claude-1") == expected + [LiveTimeline.noticePrefix + "1"])
    }

    /// The supervisor reads a cold session's conversation from disk too, Claude and Codex,
    /// without a client having watched it: bounded per session, read once per run, nothing
    /// started.
    @Test func theSupervisorReadsColdSessionsThatNobodyWatched() async throws {
        let base = try base()
        defer { try? FileManager.default.removeItem(at: base) }
        let home = try ColdHome(under: base)
        let h = try await EngineHarness(
            restoring: [cold("claude-1", .idle, agent: .claude), cold("codex-1", .idle, agent: .codex)],
            cause: .clean, home: home.home
        ) { h in
            try h.store.setConversation(ColdHome.claudeConversation, sessionId: "claude-1")
            try h.store.setConversation(ColdHome.codexThread, sessionId: "codex-1")
            try home.saveClaude(cwd: h.project)
            try home.saveCodex()
        }
        defer { h.cleanup() }
        let claude = try TranscriptFixtures.history("normal").compactMap(TimelineService.excerpt)
        #expect(!claude.isEmpty)
        let excerpts = await h.engine.timelineExcerpts(projectPath: h.projectPath)
        #expect(excerpts.count <= 2 * HostEngine.excerptsPerSession)
        #expect(excerpts.contains(claude.last!))
        // Two first reads at once share one read: neither comes back empty.
        async let first = h.engine.supervisorTimeline(sessionId: "codex-1")
        async let second = h.engine.supervisorTimeline(sessionId: "codex-1")
        let (codex, again) = await (first, second)
        #expect(again == codex)
        #expect(!codex.isEmpty && codex.count <= HostEngine.supervisorTimelineMessages)
        #expect(codex.allSatisfy { $0.hasPrefix("User: ") || $0.hasPrefix("Agent: ") })
        #expect(codex.suffix(HostEngine.excerptsPerSession).allSatisfy(excerpts.contains))
        #expect(h.recorder.specs.isEmpty)
        // Read once per run: what is on disk now is not read again.
        try FileManager.default.removeItem(atPath: home.home)
        #expect(await h.engine.supervisorTimeline(sessionId: "codex-1") == codex)
        #expect(await h.engine.supervisorTimeline(sessionId: "ghost").isEmpty)
    }

    @Test func anEngineWithoutAHomeOrATimelineReadsNothing() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        let session = try h.addSession(status: .idle)
        try h.store.setConversation(ColdHome.claudeConversation, sessionId: session.id)
        await h.engine.seedColdHistory(of: session)
        let homeless = try EngineHarness(timeline: DriveScripts.timeline())
        defer { homeless.cleanup() }
        let other = try homeless.addSession(status: .idle)
        try homeless.store.setConversation(ColdHome.claudeConversation, sessionId: other.id)
        await homeless.engine.seedColdHistory(of: other)
        #expect(await homeless.timelineIds(other.id).isEmpty)
    }
}

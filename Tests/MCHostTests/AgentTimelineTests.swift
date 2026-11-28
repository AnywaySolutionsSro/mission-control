import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A temporary `~/.codex/sessions` with one day directory and a rollout in it.
private struct RolloutDir {
    let base: URL
    let root: URL
    let day: URL

    init() throws {
        base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-cx-" + UUID().uuidString.prefix(8))
        root = base.appendingPathComponent("sessions")
        day = root.appendingPathComponent("2026/11/28")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
    }

    var rollout: URL { day.appendingPathComponent("rollout-2026-11-28T10-00-00-0f8e2c1a.jsonl") }

    @discardableResult
    func write(_ text: String = "", to url: URL? = nil) throws -> URL {
        let url = url ?? rollout
        try Data(text.utf8).write(to: url)
        return url
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: base)
    }
}

private func withRollouts(_ body: (RolloutDir) async throws -> Void) async throws {
    let dir = try RolloutDir()
    defer { dir.cleanup() }
    try await body(dir)
}

private func codexService(_ dir: RolloutDir, claudeRoot: URL? = nil) -> TimelineService {
    var roots: [AgentKind: URL] = [.codex: dir.root]
    roots[.claude] = claudeRoot
    return TimelineService(
        roots: roots, locate: { _ in nil }, makeParser: { _ in FakeParser() },
        sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }, log: { _ in })
}

@Suite struct CodexRolloutPathTests {
    @Test func theRootIsUnderTheHome() {
        #expect(CodexRolloutPath.allowedRoot(home: "/Users/me").path == "/Users/me/.codex/sessions")
    }

    @Test func aRolloutOfTheUserIsAccepted() async throws {
        try await withRollouts { dir in
            try dir.write()
            #expect(CodexRolloutPath.validate(dir.rollout.path, root: dir.root) == dir.rollout)
            let flat = try dir.write(to: dir.root.appendingPathComponent("rollout-x.jsonl"))
            #expect(CodexRolloutPath.validate(flat.path, root: dir.root) == flat)
        }
    }

    @Test func otherPathsAreRefused() async throws {
        try await withRollouts { dir in
            try dir.write()
            let root = dir.root.path
            let refused = [
                "/etc/passwd",
                root + "/2026/11/28/notes.jsonl",
                root + "/2026/11/28/rollout-x.txt",
                root + "/2026/11/28/rollout-.jsonl",
                root + "/2026/11/../11/28/rollout-2026-11-28T10-00-00-0f8e2c1a.jsonl",
                root + "/2026/./11/28/rollout-2026-11-28T10-00-00-0f8e2c1a.jsonl",
                root + "//2026/11/28/rollout-2026-11-28T10-00-00-0f8e2c1a.jsonl",
                root + "/a/b/c/d/e/rollout-x.jsonl",
                root + "/2026/11/28/rollout-missing.jsonl",
                root + "/2026/11/28/rollout-\0.jsonl",
                root + "/" + String(repeating: "a", count: Int(PATH_MAX)) + "/rollout-x.jsonl",
                dir.base.path + "/rollout-x.jsonl",
                root,
            ]
            for path in refused {
                #expect(CodexRolloutPath.validate(path, root: dir.root) == nil, "\(path.prefix(120))")
            }
        }
    }

    @Test func linksAndDirectoriesAreRefused() async throws {
        try await withRollouts { dir in
            try dir.write()
            let fm = FileManager.default
            // A link to the rollout, in the same directory.
            let link = dir.day.appendingPathComponent("rollout-link.jsonl")
            try fm.createSymbolicLink(at: link, withDestinationURL: dir.rollout)
            #expect(CodexRolloutPath.validate(link.path, root: dir.root) == nil)
            // A directory named like a rollout.
            let folder = dir.day.appendingPathComponent("rollout-dir.jsonl")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            #expect(CodexRolloutPath.validate(folder.path, root: dir.root) == nil)
            // A linked directory leading out of the root.
            let outside = dir.base.appendingPathComponent("outside")
            try fm.createDirectory(at: outside, withIntermediateDirectories: true)
            try dir.write(to: outside.appendingPathComponent("rollout-out.jsonl"))
            try fm.createSymbolicLink(at: dir.root.appendingPathComponent("escape"), withDestinationURL: outside)
            #expect(CodexRolloutPath.validate(dir.root.path + "/escape/rollout-out.jsonl", root: dir.root) == nil)
            // A root that does not exist.
            #expect(CodexRolloutPath.validate(dir.base.path + "/gone/rollout-x.jsonl", root: dir.base.appendingPathComponent("gone")) == nil)
        }
    }
}

@Suite struct AgentTimelineTests {
    @Test func eachAgentGetsItsParser() {
        #expect(TimelineService.parser(for: timelineSession(agent: .codex)) is CodexRolloutParser)
        #expect(TimelineService.parser(for: timelineSession(agent: .claude)) is ClaudeTranscriptParser)
        #expect(TimelineService.parser(for: timelineSession(agent: .unknown)) is ClaudeTranscriptParser)
    }

    @Test func codexSessionsAreNotLocatedButFollowAReportedRollout() async throws {
        try await withRollouts { dir in
            let home = dir.base.path
            let service = TimelineService.agents(home: home, log: { _ in })
            let session = timelineSession(agent: .codex)
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            #expect(client.batches.map(\.ids) == [[]])
            // A Claude transcript is not a Codex session's.
            let claude = home + "/.claude/projects/-tmp-demo/" + UUID().uuidString.lowercased() + ".jsonl"
            #expect(await service.move(session, to: claude) == false)
            await service.remove(sessionId: session.id)
        }
    }

    @Test func aReportedRolloutIsRead() async throws {
        try await withRollouts { dir in
            let service = codexService(dir)
            let session = timelineSession(agent: .codex)
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            try dir.write("a hello\n")
            #expect(await service.move(session, to: dir.rollout.path))
            await service.tick(session.id)
            #expect(client.texts == ["hello#1"])
            await service.remove(sessionId: session.id)
        }
    }

    @Test func anAgentWithoutARootHasNoTimeline() async throws {
        try await withRollouts { dir in
            try dir.write("a hello\n")
            let service = TimelineService(roots: [:], locate: { _ in dir.rollout }, makeParser: { _ in FakeParser() }, log: { _ in })
            let session = timelineSession(agent: .unknown)
            #expect(await service.move(session, to: dir.rollout.path) == false)
            let client = TimelineRecorder()
            await service.watch(session, after: nil, client: client.client)
            #expect(client.batches.map(\.ids) == [[]])
            await service.remove(sessionId: session.id)
        }
    }

    @Test func theEngineFollowsACodexRollout() async throws {
        try await withRollouts { dir in
            let service = codexService(dir)
            let h = try EngineHarness(timeline: service)
            defer { h.cleanup() }
            let session = SessionInfo(
                id: "s-1", name: "mc-demo", projectPath: h.projectPath, status: .working, lastActivity: Date(), task: nil,
                agent: .codex)
            try h.store.upsert(session)
            try dir.write("a hi\n")
            #expect(await h.engine.transcriptMoved(sessionId: "s-1", path: dir.rollout.path))
            #expect(await h.engine.transcriptMoved(sessionId: "s-1", path: dir.root.path + "/notes.jsonl") == false)
            await service.remove(sessionId: "s-1")
        }
    }

    func codexSession(_ h: EngineHarness, id: String = "s-1") throws -> SessionInfo {
        let session = SessionInfo(
            id: id, name: "mc-demo", projectPath: h.projectPath, status: .working, lastActivity: Date(), task: nil,
            agent: .codex)
        try h.store.upsert(session)
        return session
    }

    /// End to end on the host: the SessionStart hook's rollout is validated by the timeline
    /// service (the one validator), followed, kept in the store, and served to a watcher.
    /// Until then a Codex session has no conversation to serve.
    @Test func aCodexSessionStartMakesItsConversationAvailable() async throws {
        try await withRollouts { dir in
            let service = codexService(dir)
            let h = try EngineHarness(timeline: service)
            defer { h.cleanup() }
            _ = try codexSession(h)
            try dir.write("a hi\n")
            let client = OutboxRecorder()
            defer { client.stop() }
            #expect(await h.engine.handle(.watchTimeline(sessionId: "s-1", after: nil), client: client.outbox)
                == [.error("timeline not available")])

            _ = await h.engine.handleHook(h.event(.sessionStart, payload: ["transcript_path": .string(dir.rollout.path)]))
            #expect(try h.store.transcriptPath(sessionId: "s-1") == dir.rollout.path)
            #expect(await h.engine.handle(.watchTimeline(sessionId: "s-1", after: nil), client: client.outbox) == [])
            #expect(await client.waitFor { $0.contains { if case .timeline("s-1", let items, true) = $0 { items.map(\.id) == ["a"] } else { false } } })
            await service.remove(sessionId: "s-1")
        }
    }

    /// What is not an existing rollout of this user under the root is ignored, never kept.
    @Test func aCodexSessionStartCannotPointTheTimelineElsewhere() async throws {
        try await withRollouts { dir in
            let service = codexService(dir)
            let lines = Mutex<[String]>([])
            let h = try EngineHarness(log: { line in if !isFlowLog(line) { lines.withLock { $0.append(line) } } }, timeline: service)
            defer { h.cleanup() }
            _ = try codexSession(h)
            try dir.write("a hi\n")
            let outside = try dir.write(to: dir.base.appendingPathComponent("rollout-out.jsonl"))
            let hostile = [
                outside.path, "/etc/passwd", dir.day.path + "/../28/" + dir.rollout.lastPathComponent,
                NSHomeDirectory() + "/.ssh/id_ed25519", "~/.codex/sessions/2026/11/28/rollout-nope.jsonl",
                dir.root.path + "/gone/rollout-x.jsonl",
            ]
            for path in hostile {
                _ = await h.engine.handleHook(h.event(.sessionStart, payload: ["transcript_path": .string(path)]))
            }
            #expect(lines.withLock { $0 } == Array(repeating: "host: ignored a transcript path for session s-1", count: hostile.count))
            #expect(try h.store.transcriptPath(sessionId: "s-1") == nil)
            await service.remove(sessionId: "s-1")
        }
    }

    /// A restarted host finds the conversation again from the kept path; a kept path whose
    /// file is gone is ignored, and said so.
    @Test func aRestartedHostFollowsTheKeptRollout() async throws {
        try await withRollouts { dir in
            let h = try EngineHarness(timeline: codexService(dir))
            defer { h.cleanup() }
            _ = try codexSession(h)
            _ = try codexSession(h, id: "s-2")
            _ = try codexSession(h, id: "s-3")
            try dir.write("a hi\n")
            let other = try dir.write("b there\n", to: dir.day.appendingPathComponent("rollout-other.jsonl"))
            #expect(await h.engine.transcriptMoved(sessionId: "s-1", path: dir.rollout.path))
            #expect(await h.engine.transcriptMoved(sessionId: "s-2", path: other.path))
            try FileManager.default.removeItem(at: other)

            let service = codexService(dir)
            let lines = Mutex<[String]>([])
            let restarted = HostEngine(
                store: h.store, rules: .init(), tmux: TmuxController(runner: h.runner, tmux: URL(fileURLWithPath: "/t")),
                notifier: nil, paths: h.paths, config: h.config, hookBinary: h.hookBinary, clock: { Date() },
                log: { line in lines.withLock { $0.append(line) } }, timeline: service)
            try await restarted.restoreAgentState()
            #expect(lines.withLock { $0 } == ["host: the kept transcript path of session s-2 is no longer usable"])
            let client = OutboxRecorder()
            defer { client.stop() }
            #expect(await restarted.handle(.watchTimeline(sessionId: "s-1", after: nil), client: client.outbox) == [])
            #expect(await client.waitFor { $0.contains { if case .timeline("s-1", let items, true) = $0 { items.map(\.id) == ["a"] } else { false } } })
            // Never reported one: nothing to serve yet.
            #expect(await restarted.handle(.watchTimeline(sessionId: "s-3", after: nil), client: client.outbox)
                == [.error("timeline not available")])
            await service.remove(sessionId: "s-1")
        }
    }

    @Test func aPathThatCannotBeKeptIsStillFollowed() async throws {
        try await withRollouts { dir in
            let service = codexService(dir)
            let lines = Mutex<[String]>([])
            let h = try EngineHarness(log: { line in if !isFlowLog(line) { lines.withLock { $0.append(line) } } }, timeline: service)
            defer { h.cleanup() }
            _ = try codexSession(h)
            try dir.write("a hi\n")
            try h.breakUpdates("sessions")
            #expect(await h.engine.transcriptMoved(sessionId: "s-1", path: dir.rollout.path))
            #expect(lines.withLock { $0 }.contains { $0.hasPrefix("host: could not keep the transcript path of session s-1") })
            await service.remove(sessionId: "s-1")
        }
    }

    /// Without a timeline service only the hook flags are restored.
    @Test func aHostWithoutATimelineRestoresNoPaths() async throws {
        try await withHarness { h in
            try await h.engine.restoreAgentState()
            #expect(try h.store.transcriptPath(sessionId: "nope") == nil)
        }
    }
}

@Suite struct SessionAgentStoreTests {
    @Test func theAgentIsStored() throws {
        let store = try Store(path: ":memory:")
        let session = SessionInfo(
            id: "s", name: "n", projectPath: "/p", status: .idle, lastActivity: Date(timeIntervalSince1970: 1), task: nil,
            agent: .codex)
        try store.upsert(session)
        #expect(try store.sessions().map(\.agent) == [.codex])
        try store.upsert(session.with(status: .working, lastActivity: Date(timeIntervalSince1970: 2)))
        #expect(try store.sessions().map(\.agent) == [.codex])
    }

    @Test func anUnknownStoredAgentIsCorrupt() throws {
        let store = try Store(path: ":memory:")
        try store.rawDatabase.execute(
            "INSERT INTO sessions (id, name, project_path, status, last_activity, agent) VALUES ('s', 'n', '/p', 'idle', 1, 'eliza')")
        #expect(throws: StoreError.self) { try store.sessions() }
    }

    /// A database from before the column keeps its sessions; they ran Claude.
    @Test func migratingAFifthSchemaDatabaseGivesItsSessionsClaude() throws {
        let path = realTemporaryDirectory() + "/mc-migrate-agent-\(UUID().uuidString).sqlite"
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        }
        do {
            let raw = try Store(path: path).rawDatabase
            try raw.execute("DROP TABLE sessions")
            for statement in Migrations.all[0] where statement.contains("CREATE TABLE sessions") {
                try raw.execute(statement)
            }
            for migration in Migrations.all[1..<5] {
                for statement in migration where statement.contains("TABLE sessions") {
                    try raw.execute(statement)
                }
            }
            try raw.execute(
                "INSERT INTO sessions (id, name, project_path, status, last_activity, model) VALUES ('old', 'n', '/p', 'idle', 1, 'Opus')")
            try raw.execute("PRAGMA user_version = 5")
        }
        let reopened = try Store(path: path)
        let old = try #require(try reopened.sessions().first)
        #expect(old.id == "old" && old.agent == .claude && old.model == "Opus")
        #expect(try reopened.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [Int64(Migrations.all.count)])
    }
}

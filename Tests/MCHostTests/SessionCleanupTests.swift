import Darwin
import Foundation
import MCCore
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

private final class CleanupLog: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    func append(_ line: String) { lines.withLock { $0.append(line) } }
}

/// tmux lists exactly `names` (a list that `names` can change while a test runs).
private final class LiveSessions: Sendable {
    private let names = Mutex<[String]>([])
    func set(_ new: [String]) { names.withLock { $0 = new } }

    var respond: @Sendable ([String]) -> ProcessResult {
        { [self] args in
            guard args.first == "list-sessions" else { return ProcessResult(status: 0, stdout: Data(), stderr: Data()) }
            let listed = names.withLock { $0 }.map { $0 + "\n" }.joined()
            return ProcessResult(status: 0, stdout: Data(listed.utf8), stderr: Data())
        }
    }
}

private func resolved(_ id: String, session: String = "s-1", decidedAt: Date) -> DecisionRecord {
    DecisionRecord(
        id: UUID(), sessionId: session, requestId: id, toolName: "Bash", headline: "h", detail: "d",
        status: .allowed, decidedBy: .user, reason: nil, createdAt: decidedAt, decidedAt: decidedAt)
}

private func pending(_ id: String, session: String = "s-1", at: Date) -> DecisionRecord {
    DecisionRecord(
        id: UUID(), sessionId: session, requestId: id, toolName: "Bash", headline: "h", detail: "d",
        status: .pending, decidedBy: nil, reason: nil, createdAt: at, decidedAt: nil)
}

private func name(_ id: String) -> String { SessionNaming.name(project: "demo", id: id) }

private func settingsFile(_ h: EngineHarness, _ id: String) -> String {
    h.paths.settingsDir.appendingPathComponent(id + ".json").path
}

@Suite struct SessionReconcileTests {
    @Test func goneSessionsAreCleanedUpLikeRetire() async throws {
        let live = LiveSessions()
        try await withHarness(respond: live.respond) { h in
            try h.addSession(id: "s-1")
            try h.addSession(id: "s-2")
            _ = try h.paths.writeSettings(Data("{}".utf8), sessionId: "s-2")
            try h.store.insert(resolved("old", session: "s-2", decidedAt: h.clock.now))
            let recorder = await h.subscribe()
            let (task, record) = try await pendingRequest(h, recorder, envelope: h.permission(session: "s-2"))
            h.clock.advance(by: HostEngine.sessionStartGrace)
            // Started just now: stored, but tmux has not created it yet.
            try h.addSession(id: "s-3")
            live.set([name("s-1")])

            #expect(try await h.engine.reconcileSessions() == ["s-2"])

            #expect(try h.store.sessions().map(\.id) == ["s-1", "s-3"])
            #expect(!FileManager.default.fileExists(atPath: settingsFile(h, "s-2")))
            #expect(await task.value.verdict == nil)
            let expired = try #require(try h.store.decision(requestId: record.requestId))
            #expect(expired.status == .expired)
            #expect(expired.reason == HostEngine.expiredReason)
            #expect(try h.store.pendingDecisions().isEmpty)
            #expect(await recorder.waitFor { $0.contains { $0 == .sessionRemoved(id: "s-2") } })
            #expect(recorder.events.contains { $0.resolvedDecision?.id == record.id && $0.resolvedDecision?.status == .expired })
            #expect(await h.engine.waiterCount(for: record.id) == 0)
        }
    }

    @Test func noTmuxServerMeansEverySessionIsGone() async throws {
        try await withHarness(respond: { args in
            args.first == "list-sessions"
                ? ProcessResult(status: 1, stdout: Data(), stderr: Data("no server running on /tmp/tmux-501/mc-fake\n".utf8))
                : ProcessResult(status: 0, stdout: Data(), stderr: Data())
        }) { h in
            try h.addSession(id: "s-1")
            try h.addSession(id: "s-2", status: .done)
            h.clock.advance(by: HostEngine.sessionStartGrace + 1)
            #expect(try await h.engine.reconcileSessions() == ["s-1", "s-2"])
            #expect(try h.store.sessions().isEmpty)
        }
    }

    @Test func liveSessionsAndSessionsInTheStartGraceStay() async throws {
        let live = LiveSessions()
        try await withHarness(respond: live.respond) { h in
            try h.addSession(id: "s-1")
            h.clock.advance(by: HostEngine.sessionStartGrace - 1)
            try h.addSession(id: "s-2")
            live.set([name("s-2")])
            #expect(try await h.engine.reconcileSessions().isEmpty)
            #expect(try h.store.sessions().map(\.id) == ["s-1", "s-2"])
        }
    }

    @Test func startRemovesSessionsThatEndedWhileTheHostWasAway() async throws {
        let live = LiveSessions()
        try await withHarness(respond: live.respond) { h in
            try h.addSession(id: "s-1")
            try h.addSession(id: "s-2")
            try h.addSession(id: "s-3", status: .done)
            try h.store.insert(pending("p-2", session: "s-2", at: h.clock.now))
            h.clock.advance(by: HostEngine.sessionStartGrace)
            live.set([name("s-1")])
            let recorder = await h.subscribe()
            try await h.engine.start()
            #expect(try h.store.sessions().map(\.id) == ["s-1"])
            #expect(try h.store.decision(requestId: "p-2")?.status == .expired)
            #expect(await recorder.waitFor { events in
                events.contains { $0 == .sessionRemoved(id: "s-2") } && events.contains { $0 == .sessionRemoved(id: "s-3") }
            })
            #expect(recorder.events.compactMap(\.updatedSession).isEmpty)
        }
    }

    @Test func startReportsAFailureToRemoveASession() async throws {
        try await withHarness { h in
            try h.addSession()
            h.clock.advance(by: HostEngine.sessionStartGrace)
            try h.store.rawDatabase.execute(
                "CREATE TRIGGER fail_delete BEFORE DELETE ON sessions BEGIN SELECT RAISE(ABORT, 'broken'); END")
            await #expect(throws: HostEngine.StoreFailure.self) { try await h.engine.start() }
        }
    }
}

@Suite struct HostMaintenanceTests {
    @Test func maintenanceReconcilesEveryTickAndPrunesDaily() async throws {
        let live = LiveSessions()
        let log = CleanupLog()
        let h = try EngineHarness(respond: live.respond, log: log.append)
        defer { h.cleanup() }
        try h.addSession(id: "s-1")
        live.set([name("s-1")])
        let longAgo = h.clock.now.addingTimeInterval(-HostEngine.decisionRetention + 60)
        try h.store.insert(resolved("aging", decidedAt: longAgo))
        let engine = h.engine
        let task = Task { await engine.maintain(every: .milliseconds(10)) }

        h.clock.advance(by: HostEngine.sessionStartGrace)
        live.set([])
        #expect(await eventually { (try? h.store.sessions().isEmpty) == true })
        // Old enough now, but the day since the last prune has not passed.
        h.clock.advance(by: 120)
        try await Task.sleep(for: .milliseconds(50))
        #expect(try h.store.decision(requestId: "aging") != nil)
        h.clock.advance(by: HostEngine.pruneInterval)
        #expect(await eventually { (try? h.store.decision(requestId: "aging")) == .some(nil) })
        // The line is written right after the row goes.
        #expect(await eventually { log.all.contains { $0.hasPrefix("host: pruned 1 decisions resolved before") } })
        #expect(log.all.contains("host: session s-1 ended (tmux has no \(name("s-1"))); cleaned up"))

        task.cancel()
        await task.value
    }

    @Test func aFailingTickIsLoggedAndTheLoopGoesOn() async throws {
        let log = CleanupLog()
        let h = try EngineHarness(respond: { _ in ProcessResult(status: 1, stdout: Data(), stderr: Data("weird".utf8)) }, log: log.append)
        defer { h.cleanup() }
        let engine = h.engine
        let task = Task { await engine.maintain(every: .milliseconds(5)) }
        #expect(await eventually {
            log.all.filter { $0.hasPrefix("host: reconciling sessions with tmux failed") }.count >= 2
        })
        task.cancel()
        await task.value
    }
}

@Suite struct DecisionPruningTests {
    @Test func startPrunesOldResolvedDecisionsButKeepsPendingAndRecentOnes() async throws {
        try await withHarness { h in
            let now = h.clock.now
            let old = now.addingTimeInterval(-HostEngine.decisionRetention - 1)
            let recent = now.addingTimeInterval(-HostEngine.decisionRetention + 1)
            try h.store.insert(resolved("old", decidedAt: old))
            try h.store.insert(resolved("recent", decidedAt: recent))
            try h.store.insert(pending("ancient", at: old.addingTimeInterval(-1_000)))
            try h.addSession()
            try await h.engine.start()
            #expect(try h.store.decision(requestId: "old") == nil)
            #expect(try h.store.decision(requestId: "recent") != nil)
            #expect(try h.store.decision(requestId: "ancient")?.status == .pending)
        }
    }

    @Test func aPruningFailureIsLogged() async throws {
        let log = CleanupLog()
        let h = try EngineHarness(log: log.append)
        defer { h.cleanup() }
        try h.store.rawDatabase.execute("DROP TABLE decisions")
        await h.engine.pruneDecisions()
        #expect(log.all.contains { $0.hasPrefix("host: pruning decisions failed") })
    }

    @Test func storePrunesOnlyResolvedDecisionsBeforeTheCutoff() throws {
        let store = try Store(path: ":memory:")
        let cutoff = Date(timeIntervalSince1970: 1_000)
        try store.insert(resolved("a", decidedAt: Date(timeIntervalSince1970: 999)))
        try store.insert(resolved("b", decidedAt: cutoff))
        try store.insert(pending("c", at: Date(timeIntervalSince1970: 1)))
        let expiring = pending("d", at: Date(timeIntervalSince1970: 1))
        try store.insert(expiring)
        try store.expire(id: expiring.id, at: Date(timeIntervalSince1970: 2), reason: "gone")
        #expect(try store.pruneDecisions(resolvedBefore: cutoff) == 2)
        #expect(try store.pruneDecisions(resolvedBefore: cutoff) == 0)
        #expect(try store.decision(requestId: "b") != nil)
        #expect(try store.decision(requestId: "c")?.status == .pending)
        // Outside pruning, decisions are still an audit trail.
        #expect(throws: (any Error).self) { try store.rawDatabase.execute("DELETE FROM decisions WHERE request_id = 'b'") }
    }

    @Test func pendingDecisionsCannotBeDeletedEvenDuringMaintenance() throws {
        let store = try Store(path: ":memory:")
        try store.insert(pending("c", at: Date(timeIntervalSince1970: 1)))
        try store.rawDatabase.execute("UPDATE maintenance SET active = 1 WHERE id = 1")
        #expect(throws: (any Error).self) { try store.rawDatabase.execute("DELETE FROM decisions") }
    }
}

@Suite struct OrphanSettingsTests {
    @Test func startDeletesOnlyOrphanedRegularSettingsFiles() async throws {
        let log = CleanupLog()
        let h = try EngineHarness(log: log.append)
        defer { h.cleanup() }
        let dir = h.paths.settingsDir
        let fm = FileManager.default
        try h.addSession(id: "s-1")
        _ = try h.paths.writeSettings(Data("{}".utf8), sessionId: "s-1")
        _ = try h.paths.writeSettings(Data("{}".utf8), sessionId: "gone-1")
        let target = h.base.appendingPathComponent("target.json")
        try Data("keep".utf8).write(to: target)
        symlink(target.path, dir.appendingPathComponent("link-1.json").path)
        for other in ["notes.txt", "bad name.json", "gone-2.json.tmp"] {
            try Data().write(to: dir.appendingPathComponent(other))
        }
        try fm.createDirectory(at: dir.appendingPathComponent("folder.json"), withIntermediateDirectories: false)

        try await h.engine.start()

        let left = try fm.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(left == ["bad name.json", "folder.json", "gone-2.json.tmp", "link-1.json", "notes.txt", "s-1.json"])
        #expect(try Data(contentsOf: target) == Data("keep".utf8))
        #expect(log.all.contains("host: removed the orphaned settings of session gone-1"))
    }

    @Test func aFileThatCannotBeDeletedIsLeftAndNotReported() throws {
        let h = try EngineHarness()
        let locked = try h.paths.writeSettings(Data("{}".utf8), sessionId: "locked")
        #expect(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
        defer {
            chflags(locked.path, 0)
            h.cleanup()
        }
        #expect(try h.paths.removeOrphanSettings(keeping: []).isEmpty)
        #expect(FileManager.default.fileExists(atPath: locked.path))
    }

    @Test func anInsecureSettingsDirectoryIsLoggedAndLeftAlone() async throws {
        let log = CleanupLog()
        let h = try EngineHarness(log: log.append)
        defer { h.cleanup() }
        _ = try h.paths.writeSettings(Data("{}".utf8), sessionId: "gone-1")
        #expect(chmod(h.paths.settingsDir.path, 0o755) == 0)
        await h.engine.removeOrphanSettings()
        #expect(log.all.contains { $0.hasPrefix("host: removing orphaned settings failed") })
        #expect(FileManager.default.fileExists(atPath: settingsFile(h, "gone-1")))
    }
}

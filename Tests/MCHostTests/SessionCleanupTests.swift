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

@Suite struct SessionReconcileTests {
    /// A driven session has no tmux session of its own: its driver says when its agent is
    /// gone, so tmux not listing it removes nothing, with or without a server.
    @Test func noSessionIsRemovedForWhatTmuxLists() async throws {
        let live = LiveSessions()
        try await withHarness(respond: live.respond) { h in
            try h.addSession(id: "s-1")
            try h.addSession(id: "s-2", status: .done)
            h.clock.advance(by: 3_600)
            live.set([name("s-1")])
            try await h.engine.reconcileSessions()
            #expect(try h.store.sessions().map(\.id) == ["s-1", "s-2"])
        }
        try await withHarness(respond: { args in
            args.first == "list-sessions"
                ? ProcessResult(status: 1, stdout: Data(), stderr: Data("no server running on /tmp/tmux-501/mc-fake\n".utf8))
                : ProcessResult(status: 0, stdout: Data(), stderr: Data())
        }) { h in
            try h.addSession(id: "s-1")
            try await h.engine.reconcileSessions()
            #expect(try h.store.sessions().map(\.id) == ["s-1"])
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
        let longAgo = h.clock.now.addingTimeInterval(-HostEngine.decisionRetention + 60)
        try h.store.insert(resolved("aging", decidedAt: longAgo))
        let engine = h.engine
        let task = Task { await engine.maintain(every: .milliseconds(10)) }

        // Each tick lists tmux's sessions; a session it does not list stays.
        #expect(await eventually { h.runner.calls.filter { $0.contains("list-sessions") }.count >= 2 })
        #expect(try h.store.sessions().map(\.id) == ["s-1"])
        // Old enough now, but the day since the last prune has not passed.
        h.clock.advance(by: 120)
        try await Task.sleep(for: .milliseconds(50))
        #expect(try h.store.decision(requestId: "aging") != nil)
        h.clock.advance(by: HostEngine.pruneInterval)
        #expect(await eventually { (try? h.store.decision(requestId: "aging")) == .some(nil) })
        // The line is written right after the row goes.
        #expect(await eventually { log.all.contains { $0.hasPrefix("host: pruned 1 decisions resolved before") } })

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
            // A pending one is never pruned. Nothing waits on it after a restart, so it expired.
            #expect(try h.store.decision(requestId: "ancient")?.status == .expired)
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

/// What the terminal engine of earlier builds left in the data folder goes at the host's
/// start: only this user's own files of the expected kind, never through a symlink.
@Suite struct OldEngineFilesTests {
    /// A listening Unix socket at `path`, as the hook socket was; its descriptor is closed.
    private func makeSocket(_ path: String) throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            _ = path.utf8CString.withUnsafeBytes { raw.copyMemory(from: $0) }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(bound == 0)
    }

    @Test func startRemovesTheSettingsTheHookSocketAndTheHookCopy() async throws {
        let log = CleanupLog()
        let h = try EngineHarness(log: log.append)
        defer { h.cleanup() }
        let fm = FileManager.default
        let root = h.paths.root
        let settings = root.appendingPathComponent("settings")
        try fm.createDirectory(at: settings, withIntermediateDirectories: false)
        for id in ["s-1", "0f8e2c1a-0000-4000-8000-000000000001"] {
            try Data("{}".utf8).write(to: settings.appendingPathComponent(id + ".json"))
        }
        try makeSocket(root.appendingPathComponent(HostPaths.oldHookSocketName).path)
        try fm.createDirectory(at: h.paths.binDir, withIntermediateDirectories: false)
        try Data("#!/bin/sh\n".utf8).write(to: h.paths.binDir.appendingPathComponent(HostPaths.oldHookName))
        try Data("relay".utf8).write(to: h.paths.installedRelay)

        try await h.engine.start()

        #expect(!fm.fileExists(atPath: settings.path))
        #expect(!fm.fileExists(atPath: root.appendingPathComponent(HostPaths.oldHookSocketName).path))
        #expect(!fm.fileExists(atPath: h.paths.binDir.appendingPathComponent(HostPaths.oldHookName).path))
        // Nothing else of the folder goes.
        #expect(fm.fileExists(atPath: h.paths.installedRelay.path))
        #expect(log.all.contains("host: removed 5 files the terminal engine left in the data folder"))
        // Once gone, a later start finds nothing and says nothing.
        try await h.engine.start()
        #expect(log.all.filter { $0.hasPrefix("host: removed ") }.count == 1)
    }

    @Test func onlyOwnRegularJSONFilesLeaveTheSettingsFolder() throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        let fm = FileManager.default
        let settings = h.paths.root.appendingPathComponent("settings")
        try fm.createDirectory(at: settings, withIntermediateDirectories: false)
        try Data("{}".utf8).write(to: settings.appendingPathComponent("gone-1.json"))
        let target = h.base.appendingPathComponent("target.json")
        try Data("keep".utf8).write(to: target)
        symlink(target.path, settings.appendingPathComponent("link-1.json").path)
        try Data().write(to: settings.appendingPathComponent("notes.txt"))
        try fm.createDirectory(at: settings.appendingPathComponent("folder.json"), withIntermediateDirectories: false)
        let locked = settings.appendingPathComponent("locked.json")
        try Data("{}".utf8).write(to: locked)
        #expect(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(locked.path, 0) }

        #expect(h.paths.removeOldEngineFiles() == ["settings/gone-1.json"])

        // A link, another kind of file, a folder and a file that cannot go stay; so does the folder.
        let left = try fm.contentsOfDirectory(atPath: settings.path).sorted()
        #expect(left == ["folder.json", "link-1.json", "locked.json", "notes.txt"])
        #expect(try Data(contentsOf: target) == Data("keep".utf8))
    }

    @Test func aSettingsFolderThatIsALinkAndWrongKindsAreLeftAlone() throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        let fm = FileManager.default
        let root = h.paths.root
        // The settings folder a link to a folder elsewhere: nothing in it is touched.
        let elsewhere = h.base.appendingPathComponent("elsewhere")
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        try Data("{}".utf8).write(to: elsewhere.appendingPathComponent("s-1.json"))
        symlink(elsewhere.path, root.appendingPathComponent("settings").path)
        // A regular file where the socket was, and a link where the hook copy was.
        try Data("mine".utf8).write(to: root.appendingPathComponent(HostPaths.oldHookSocketName))
        try fm.createDirectory(at: h.paths.binDir, withIntermediateDirectories: false)
        let hook = h.base.appendingPathComponent("hook-target")
        try Data("hook".utf8).write(to: hook)
        symlink(hook.path, h.paths.binDir.appendingPathComponent(HostPaths.oldHookName).path)

        #expect(h.paths.removeOldEngineFiles().isEmpty)

        #expect(fm.fileExists(atPath: elsewhere.appendingPathComponent("s-1.json").path))
        #expect(fm.fileExists(atPath: root.appendingPathComponent(HostPaths.oldHookSocketName).path))
        #expect(try Data(contentsOf: hook) == Data("hook".utf8))
        // Another user's file is not this user's to remove.
        let etc = open("/private/etc", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        defer { close(etc) }
        #expect(HostPaths.removeOwn("hosts", kind: S_IFREG, in: etc) == false)
        #expect(fm.fileExists(atPath: "/private/etc/hosts"))
        // A folder that cannot be listed has no entries.
        #expect(HostPaths.names(in: -1).isEmpty)
        let file = open("/private/etc/hosts", O_RDONLY | O_CLOEXEC)
        defer { close(file) }
        #expect(HostPaths.names(in: file).isEmpty)
    }

    /// A `bin` folder that is a link to a folder elsewhere is not followed: the old hook copy
    /// there stays.
    @Test func aLinkedBinFolderIsNotFollowed() throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        let fm = FileManager.default
        let elsewhere = h.base.appendingPathComponent("elsewhere-bin")
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        let hook = elsewhere.appendingPathComponent(HostPaths.oldHookName)
        try Data("hook".utf8).write(to: hook)
        #expect(!fm.fileExists(atPath: h.paths.binDir.path))
        symlink(elsewhere.path, h.paths.binDir.path)

        #expect(h.paths.removeOldEngineFiles().isEmpty)

        #expect(try Data(contentsOf: hook) == Data("hook".utf8))
    }
}

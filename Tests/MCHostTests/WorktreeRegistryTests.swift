import Foundation
import Testing
@testable import MCHost

/// G9: the worktree list on disk is private, validated and never trusted blindly.
struct WorktreeRegistryTests {
    let base: URL
    let registry: WorktreeRegistry

    init() throws {
        base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-reg-" + UUID().uuidString.prefix(8))
        try HostPaths(root: base).prepare()
        registry = WorktreeRegistry(hostRoot: base)
    }

    var file: URL { base.appendingPathComponent("worktrees/registry.json") }

    func record(_ id: String = "s-1", repo: String = "/r/demo", branch: String = "mc/s-1-x", ended: Bool = false) -> WorktreeRecord {
        WorktreeRecord(
            sessionId: id, repoPath: repo,
            path: base.appendingPathComponent("worktrees/\(WorktreeRegistry.repoKey(repo))/\(id)").path,
            branch: branch, base: String(repeating: "a", count: 40), createdAt: Date(timeIntervalSince1970: 1), ended: ended)
    }

    func write(_ text: String) throws {
        try HostPaths.secureDirectory(base.appendingPathComponent("worktrees").path)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    @Test func recordsArePersistedPrivately() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try registry.insert(record())
        try registry.insert(record("s-2", ended: true))
        try registry.markEnded("s-1")
        let reloaded = WorktreeRegistry(hostRoot: base)
        #expect(reloaded.all.map(\.sessionId).sorted() == ["s-1", "s-2"])
        #expect(reloaded.record(for: "s-1")?.ended == true)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        try registry.remove("s-1")
        #expect(WorktreeRegistry(hostRoot: base).all.map(\.sessionId) == ["s-2"])
    }

    @Test func repoKeysAreStableHashes() {
        #expect(WorktreeRegistry.repoKey("/r/demo") == WorktreeRegistry.repoKey("/r/demo"))
        #expect(WorktreeRegistry.repoKey("/r/demo") != WorktreeRegistry.repoKey("/r/demo2"))
        #expect(WorktreeRegistry.repoKey("/r/demo").count == 16)
    }

    @Test func recordsThatDoNotCheckOutAreRefused() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let wrongPath = WorktreeRecord(
            sessionId: "s-1", repoPath: "/r", path: "/tmp/elsewhere", branch: "mc/x",
            base: String(repeating: "a", count: 40), createdAt: .distantPast, ended: false)
        for bad in [
            record("../x"), record(repo: "relative"), record(branch: "-f"), wrongPath,
            WorktreeRecord(sessionId: "s-1", repoPath: "/r/demo", path: record().path, branch: "mc/x", base: "HEAD",
                           createdAt: .distantPast, ended: false),
        ] {
            #expect(!registry.isValid(bad))
            #expect(throws: HostPathsError.self) { try registry.insert(bad) }
        }
        #expect(registry.all.isEmpty)
    }

    @Test func aHostileOrBrokenFileReadsAsEmpty() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try write("not json")
        #expect(WorktreeRegistry(hostRoot: base).all.isEmpty)
        try write(String(repeating: " ", count: WorktreeRegistry.maxFileBytes + 1))
        #expect(WorktreeRegistry(hostRoot: base).all.isEmpty)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "/etc/hosts")
        #expect(WorktreeRegistry(hostRoot: base).all.isEmpty)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        #expect(WorktreeRegistry(hostRoot: base).all.isEmpty)
    }

    @Test func invalidAndDuplicateRecordsAreDropped() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let encoder = JSONEncoder()
        let good = record()
        let twin = record(branch: "mc/other")
        let escaping = WorktreeRecord(
            sessionId: "s-9", repoPath: "/r", path: "/Users/me/code/r", branch: "mc/x",
            base: String(repeating: "a", count: 40), createdAt: .distantPast, ended: true)
        try write(String(decoding: try encoder.encode([good, twin, escaping]), as: UTF8.self))
        let loaded = WorktreeRegistry(hostRoot: base)
        #expect(loaded.all == [good])
    }

    @Test func aSessionIdMustBeSafe() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(throws: HostPathsError.invalidSessionId) { try registry.preparePath(repoPath: "/r", sessionId: "A/../b") }
        #expect(throws: HostPathsError.invalidSessionId) { try registry.preparePath(repoPath: "/r", sessionId: "") }
        #expect(WorktreeRegistry.isSafeSessionId(String(repeating: "a", count: 128)))
        #expect(!WorktreeRegistry.isSafeSessionId(String(repeating: "a", count: 129)))
        // A worktrees folder that is not private is refused.
        try FileManager.default.createDirectory(at: base.appendingPathComponent("worktrees"), withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base.appendingPathComponent("worktrees").path)
        #expect(throws: HostPathsError.self) { try registry.preparePath(repoPath: "/r", sessionId: "s-1") }
        #expect(throws: HostPathsError.self) { try registry.insert(record()) }
    }

    @Test func theListIsBounded() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let many = (0..<WorktreeRegistry.maxRecords + 5).map { record("s-\($0)") }
        try write(String(decoding: try JSONEncoder().encode(many), as: UTF8.self))
        let loaded = WorktreeRegistry(hostRoot: base)
        #expect(loaded.all.count == WorktreeRegistry.maxRecords)
        #expect(throws: HostPathsError.writeFailed("too many worktrees")) { try loaded.insert(record("s-new")) }
        try loaded.insert(record("s-0", ended: true))
        #expect(loaded.record(for: "s-0")?.ended == true)
    }
}

/// After the folder's move to `Octopod`, records made under `MissionControl` still load.
@Suite struct WorktreeRegistryMigrationTests {
    @Test func recordsUnderTheOldFolderSurviveTheMove() throws {
        let support = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-regmv-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: support) }
        let old = DataFolderMigration.legacyFolder(in: support)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try HostPaths(root: old).prepare()
        let path = old.appendingPathComponent("worktrees/\(WorktreeRegistry.repoKey("/r/demo"))/s-1").path
        let record = WorktreeRecord(
            sessionId: "s-1", repoPath: "/r/demo", path: path, branch: "mc/s-1-x",
            base: String(repeating: "a", count: 40), createdAt: Date(timeIntervalSince1970: 1), ended: false)
        try WorktreeRegistry(hostRoot: old).insert(record)

        let moved = DataFolderMigration.run(support: support)
        #expect(moved.outcome == .moved)
        let registry = WorktreeRegistry(hostRoot: moved.root)
        #expect(registry.record(for: "s-1")?.path == path)
        // New worktrees go under the new folder.
        let fresh = try registry.preparePath(repoPath: "/r/demo", sessionId: "s-2")
        #expect(fresh.hasPrefix(moved.root.appendingPathComponent("worktrees").path + "/"))
    }

    @Test func withoutTheMoveOldPathsAreStillRefused() throws {
        let support = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-regmv-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: support) }
        let new = DataFolderMigration.currentFolder(in: support)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try HostPaths(root: new).prepare()
        let registry = WorktreeRegistry(hostRoot: new)
        #expect(registry.legacyRoot == nil)
        let path = DataFolderMigration.legacyFolder(in: support)
            .appendingPathComponent("worktrees/\(WorktreeRegistry.repoKey("/r/demo"))/s-1").path
        let record = WorktreeRecord(
            sessionId: "s-1", repoPath: "/r/demo", path: path, branch: "mc/s-1-x",
            base: String(repeating: "a", count: 40), createdAt: Date(timeIntervalSince1970: 1), ended: false)
        #expect(!registry.isValid(record))
    }
}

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

}

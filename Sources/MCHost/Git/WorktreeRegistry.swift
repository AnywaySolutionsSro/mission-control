import CryptoKit
import Darwin
import Foundation
import Synchronization

/// One session's worktree, remembered until it is removed.
struct WorktreeRecord: Codable, Equatable, Sendable {
    let sessionId: String
    /// The project's own checkout the worktree belongs to.
    let repoPath: String
    let path: String
    let branch: String
    /// The commit the branch was made from.
    let base: String
    let createdAt: Date
    /// The session is gone; the worktree was kept because it still held work.
    var ended: Bool
}

/// Where session worktrees live and which exist.
///
/// Worktrees are made outside every repository so they never show up in one's
/// `git status`: `<host folder>/worktrees/<16 hex of SHA-256(repo path)>/<session id>`,
/// i.e. `~/Library/Application Support/Octopod/worktrees/…`. Both directory levels
/// are private (0700, ours, not symlinks). The list is kept in `worktrees/registry.json`
/// (0600, written atomically); records that do not check out on load are dropped. Records
/// made before the folder's move from `MissionControl` keep their old paths, which the link
/// left at the old path still leads to (`DataFolderMigration`).
final class WorktreeRegistry: Sendable {
    static let repoKeyLength = 16
    static let maxRecords = 1_000
    static let maxFileBytes = 1 << 20

    let root: URL
    /// `worktrees` under the pre-rename folder, when that is a link to this one.
    let legacyRoot: URL?
    private let file: URL
    private let records: Mutex<[String: WorktreeRecord]>

    init(hostRoot: URL) {
        root = hostRoot.appendingPathComponent("worktrees")
        legacyRoot = DataFolderMigration.legacyAlias(of: hostRoot)?.appendingPathComponent("worktrees")
        file = root.appendingPathComponent("registry.json")
        records = Mutex([:])
        let loaded = Self.load(file).filter { isValid($0) }
        records.withLock { $0 = Dictionary(loaded.map { ($0.sessionId, $0) }, uniquingKeysWith: { first, _ in first }) }
    }

    // MARK: Paths

    static func repoKey(_ repoPath: String) -> String {
        SHA256.hash(data: Data(repoPath.utf8)).map { String(format: "%02x", $0) }.joined().prefix(repoKeyLength).description
    }

    /// The worktree path for a session, creating its parent directories (0700). Throws for
    /// a session id that cannot name a directory or a parent that is not ours.
    func preparePath(repoPath: String, sessionId: String) throws -> String {
        guard Self.isSafeSessionId(sessionId) else { throw HostPathsError.invalidSessionId }
        let parent = root.appendingPathComponent(Self.repoKey(repoPath))
        try HostPaths.secureDirectory(root.path)
        try HostPaths.secureDirectory(parent.path)
        return parent.appendingPathComponent(sessionId).path
    }

    /// Lower-case letters, digits and `-`, 1…128 bytes (the host's session ids are UUIDs).
    static func isSafeSessionId(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count)
            && id.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    /// Directly inside `<root>/<repo key>/` (or the same place under the pre-rename
    /// folder's link), named by the session.
    func isValid(_ record: WorktreeRecord) -> Bool {
        Self.isSafeSessionId(record.sessionId)
            && record.repoPath.hasPrefix("/")
            && ([root] + [legacyRoot].compactMap { $0 }).contains { place in
                record.path == place.appendingPathComponent(Self.repoKey(record.repoPath))
                    .appendingPathComponent(record.sessionId).path
            }
            && BranchName.isSafe(record.branch)
            && CommitHash.isValid(record.base)
    }

    // MARK: Records

    func record(for sessionId: String) -> WorktreeRecord? {
        records.withLock { $0[sessionId] }
    }

    var all: [WorktreeRecord] {
        records.withLock { Array($0.values) }.sorted { $0.createdAt < $1.createdAt }
    }

    func insert(_ record: WorktreeRecord) throws {
        guard isValid(record) else { throw HostPathsError.refusedFile(record.path) }
        try update { list in
            guard list[record.sessionId] != nil || list.count < Self.maxRecords else { throw HostPathsError.writeFailed("too many worktrees") }
            list[record.sessionId] = record
        }
    }

    func markEnded(_ sessionId: String) throws {
        try update { $0[sessionId]?.ended = true }
    }

    func remove(_ sessionId: String) throws {
        try update { $0[sessionId] = nil }
    }

    /// Applies `change` and saves; on a failed save the list stays as it was.
    private func update(_ change: (inout [String: WorktreeRecord]) throws -> Void) throws {
        try records.withLock { list in
            var copy = list
            try change(&copy)
            try save(Array(copy.values))
            list = copy
        }
    }

    // MARK: File

    private func save(_ list: [WorktreeRecord]) throws {
        try HostPaths.secureDirectory(root.path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(list.sorted { $0.sessionId < $1.sessionId })
        // Atomic: a new file renamed over the old one (never following a link there), in
        // a private folder, then made 0600.
        try data.write(to: file, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// A missing, foreign, oversized or malformed file is an empty list: never trusted.
    private static func load(_ file: URL) -> [WorktreeRecord] {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              let data = try? handle.read(upToCount: maxFileBytes + 1), data.count <= maxFileBytes,
              let list = try? JSONDecoder().decode([WorktreeRecord].self, from: data)
        else { return [] }
        return Array(list.prefix(maxRecords))
    }
}

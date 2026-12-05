import Darwin
import Foundation
import MCProtocol

/// The log of what housekeeping removed: one JSON file (mode 600) in the app's data folder,
/// newest first, at most `maxRecords` records no older than `keptFor`.
///
/// The file is read without following a link and only when it is a regular file of the
/// user's. One that cannot be read reads as empty and is said in the host's log; it is
/// never written over: a damaged file is first moved aside (`<file>.damaged`), and nothing
/// is written where something other than the user's own file is in the way.
struct CleanupLog: Sendable {
    static let maxRecords = 200
    static let keptFor: TimeInterval = 30 * 86_400
    /// The longest path or Trash path, note and class a record holds, in bytes. A longer one
    /// is cut when the record is written (`fitted`).
    static let maxPathBytes = 1_024
    static let maxNoteBytes = 400
    static let maxClassBytes = 64
    /// The longest branch name a record keeps; a longer one is dropped, never cut (a cut
    /// name would name another branch).
    static let maxBranchBytes = 256
    /// The largest file read. A full log fits: 200 records of at most 2 × 1 024 + 400 + 64
    /// bytes of text, six times that when every byte has to be escaped in JSON (3 MiB),
    /// and under 300 bytes each for the rest.
    static let maxFileBytes = 4 << 20

    let file: URL
    let log: @Sendable (String) -> Void

    init(file: URL, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.file = file
        self.log = log
    }

    enum Stored: Equatable {
        case records([CleanupRecord])
        case missing
        /// Too large, or not this log's JSON.
        case damaged
        /// A link, a folder, someone else's file, or one that cannot be opened.
        case refused
    }

    /// Newest first, expired ones dropped. Empty when the file cannot be read.
    func all(now: Date) -> [CleanupRecord] {
        switch stored() {
        case .records(let records): return Self.kept(records, now: now)
        case .missing: return []
        case .damaged, .refused:
            log("host: the cleanup log could not be read; it shows as empty")
            return []
        }
    }

    /// Adds `records` (in the order they happened), each cut to the log's limits, and drops
    /// what is expired or over the limit. With no records it only proves that the log can
    /// be written, which is asked before anything is removed.
    func append(_ records: [CleanupRecord], now: Date) throws {
        try save(records.reversed().map(Self.fitted) + writable(), now: now)
    }

    /// The record with its text cut to the log's limits (a path keeps its last component,
    /// `HousekeepingWire.cutKeepingLeaf`). A Trash path or branch too long to keep whole is
    /// dropped: a cut one would name something else, and its `trashIdentity` goes with it. It
    /// stays `restorable` only while its path and Trash path are whole; `displayPath` is never stored.
    static func fitted(_ record: CleanupRecord) -> CleanupRecord {
        let trashPath = record.trashPath.flatMap { $0.utf8.count <= maxPathBytes ? $0 : nil }
        let isWhole = record.path.utf8.count <= maxPathBytes && trashPath != nil
        return CleanupRecord(
            id: record.id, at: record.at, path: HousekeepingWire.cutKeepingLeaf(record.path, maxBytes: maxPathBytes),
            bytes: max(record.bytes, 0), cleanupClass: SupervisorText.bounded(record.cleanupClass, maxBytes: maxClassBytes),
            outcome: record.outcome, trashPath: trashPath, note: SupervisorText.bounded(record.note, maxBytes: maxNoteBytes),
            automatic: record.automatic, restorable: record.restorable.map { $0 && isWhole },
            mergedInto: record.mergedInto.flatMap { $0.utf8.count <= maxBranchBytes ? $0 : nil },
            trashIdentity: trashPath == nil ? nil : record.trashIdentity)
    }

    /// Puts `record` in the place of the one with its id; changes nothing when there is none.
    func replace(_ record: CleanupRecord, now: Date) throws {
        try save(writable().map { $0.id == record.id ? Self.fitted(record) : $0 }, now: now)
    }

    /// What the file holds, for a write: a damaged file is moved aside first, and a file
    /// that is not ours to read is not ours to replace.
    private func writable() throws -> [CleanupRecord] {
        switch stored() {
        case .records(let records): return records
        case .missing: return []
        case .damaged:
            guard rename(file.path, file.path + ".damaged") == 0 else { throw HostPathsError.writeFailed(file.path) }
            log("host: the cleanup log was damaged; it was kept as \(file.lastPathComponent).damaged")
            return []
        case .refused: throw HostPathsError.refusedFile(file.path)
        }
    }

    private func save(_ records: [CleanupRecord], now: Date) throws {
        // (The folder is the user's own private one, as for the worktree registry.)
        try HostPaths.secureDirectory(file.deletingLastPathComponent().path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Atomic: a new file renamed over the old one, never following a link there.
        try encoder.encode(Self.kept(records, now: now)).write(to: file, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// Valid records no older than `keptFor`, newest first (as stored among equals), at most `maxRecords`.
    static func kept(_ records: [CleanupRecord], now: Date) -> [CleanupRecord] {
        let fresh = records.filter { isValid($0) && now.timeIntervalSince($0.at) <= keptFor }
        let ordered = fresh.enumerated().sorted { ($1.element.at, $0.offset) < ($0.element.at, $1.offset) }
        return Array(ordered.map(\.element).prefix(maxRecords))
    }

    /// What a stored record must be to be read back: absolute paths and text within the
    /// limits (as `fitted` writes them). A record is shown to the user, and its Trash path
    /// is what a restore would move.
    static func isValid(_ record: CleanupRecord) -> Bool {
        let paths = [record.path] + [record.trashPath].compactMap { $0 }
        return paths.allSatisfy { $0.hasPrefix("/") && $0.utf8.count <= maxPathBytes }
            && record.note.utf8.count <= maxNoteBytes && record.cleanupClass.utf8.count <= maxClassBytes && record.bytes >= 0
            && (record.mergedInto?.utf8.count ?? 0) <= maxBranchBytes
    }

    func stored() -> Stored {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return errno == ENOENT ? .missing : .refused }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { return .refused }
        guard let data = try? handle.read(upToCount: Self.maxFileBytes + 1), data.count <= Self.maxFileBytes,
              let records = try? JSONDecoder().decode([CleanupRecord].self, from: data)
        else { return .damaged }
        return .records(records)
    }
}

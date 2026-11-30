import CryptoKit
import Darwin
import Foundation

/// Writes a config change the user clicked (spec §15.4). All files or none:
///
/// 1. every file must still be what the diff was made from (its SHA-256), checked before
///    anything is written;
/// 2. every backup is written first, then the folder's record (`ConfigBackups`);
/// 3. each file's hash is checked once more, then it is written to a temporary sibling and
///    renamed over it, with the mode, owner and group the file had (a new file: 644, or 755
///    when it is executable); temporary siblings an earlier crash left are removed first;
/// 4. when one write fails, every file already written is put back and the backup folder
///    is removed.
///
/// A test process can never write into the user's real home: the writer refuses any path
/// below `guardedHome`, which is the real home when the process runs tests
/// (`testProcessHome`) and nil in the app.
struct ConfigWriter: Sendable {
    enum Failure: Error, Equatable {
        case changedSince(String), backupFailed, writeFailed(String)
    }

    /// No path below it is ever written; nil outside tests.
    let guardedHome: String?

    init(guardedHome: String? = ConfigWriter.testProcessHome()) {
        self.guardedHome = guardedHome
    }

    // MARK: - Apply

    func apply(_ changes: [PlannedChange], backups: ConfigBackups, folder: URL, messageId: UUID, at date: Date) throws(Failure) {
        try refuseGuarded(changes)
        for change in changes where Self.sha256(Self.readRegular(change.path, maxBytes: ConfigChangePolicy.maxBytes)?.data)
            != change.wire.baseSHA256
        {
            throw .changedSince(change.wire.displayPath)
        }
        do {
            try backups.create(folder)
            for (index, change) in changes.enumerated() {
                if let old = change.old { try backups.write(old, named: Self.backupName(index, change), in: folder) }
            }
            try backups.save(ConfigBackups.Manifest(messageId: messageId, appliedAt: date, undone: false), in: folder)
        } catch {
            if error != .exists { backups.remove(folder) }
            throw .backupFailed
        }
        Self.sweep(changes)
        for (index, change) in changes.enumerated() {
            // Checked again just before the rename: an agent may have rewritten the file meanwhile.
            let unchanged = Self.sha256(Self.readRegular(change.path, maxBytes: ConfigChangePolicy.maxBytes)?.data) == change.wire.baseSHA256
            guard unchanged, Self.replace(change.path, with: change.new, mode: change.mode) else {
                restore(changes.prefix(index))
                backups.remove(folder)
                throw unchanged ? .writeFailed(change.wire.displayPath) : .changedSince(change.wire.displayPath)
            }
        }
    }

    /// Removes the temporary siblings an earlier write of these files left behind (a crash
    /// between the write and the rename): only names `replace` makes for them.
    static func sweep(_ changes: [PlannedChange]) {
        for change in changes {
            let url = URL(fileURLWithPath: change.path)
            let folder = url.deletingLastPathComponent()
            let prefix = "." + url.lastPathComponent + ".octopod-"
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names where name.hasPrefix(prefix) && isTemporary(String(name.dropFirst(prefix.count))) {
                unlink(folder.appendingPathComponent(name).path)
            }
        }
    }

    /// Eight lowercase hex digits and ".tmp".
    private static func isTemporary(_ rest: String) -> Bool {
        rest.count == 12 && rest.hasSuffix(".tmp") && rest.prefix(8).allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    /// Puts back the files of `written`: an old file's bytes, or no file where it was new.
    private func restore(_ written: ArraySlice<PlannedChange>) {
        for change in written {
            if let old = change.old {
                _ = Self.replace(change.path, with: old, mode: change.mode)
            } else {
                unlink(change.path)
            }
        }
    }

    // MARK: - Undo

    /// Restores every file, all or none, and only when each is still exactly as the change
    /// wrote it (its `newSHA256`): else nothing is written and the files changed since are
    /// named (`changedSince`). A backup is written back; a file the change made is removed.
    /// When one write fails, the files already restored get the change's content back.
    /// Undoing twice is refused by the caller (the record).
    func undo(_ changes: [PlannedChange], backups: ConfigBackups, folder: URL) throws(Failure) {
        try refuseGuarded(changes)
        let current = changes.map { Self.readRegular($0.path, maxBytes: ConfigChangePolicy.maxBytes) }
        let changed = zip(changes, current).filter { Self.sha256($1?.data) != $0.wire.newSHA256 }.map(\.0.wire.displayPath)
        guard changed.isEmpty else { throw .changedSince(changed.joined(separator: ", ")) }
        var olds: [Data?] = []
        for (index, change) in changes.enumerated() {
            guard !change.wire.isNew else {
                olds.append(nil)
                continue
            }
            guard let old = backups.read(named: Self.backupName(index, change), in: folder) else { throw .backupFailed }
            olds.append(old)
        }
        for (index, change) in changes.enumerated() {
            // `current` is non-nil here: a missing file has no hash to match.
            let now = current[index]!
            let restored = olds[index].map { Self.replace(change.path, with: $0, mode: now.mode) } ?? (unlink(change.path) == 0)
            guard restored else {
                for earlier in 0..<index {
                    _ = Self.replace(changes[earlier].path, with: current[earlier]!.data, mode: current[earlier]!.mode)
                }
                throw .writeFailed(change.wire.displayPath)
            }
        }
    }

    static func backupName(_ index: Int, _ change: PlannedChange) -> String {
        "\(index)-" + (change.path as NSString).lastPathComponent
    }

    // MARK: - The test guard

    private func refuseGuarded(_ changes: [PlannedChange]) throws(Failure) {
        guard let guardedHome else { return }
        for change in changes where change.path == guardedHome || change.path.hasPrefix(guardedHome + "/") {
            throw .writeFailed(change.wire.displayPath)
        }
    }

    /// The real home of the user (from the account, not `$HOME`) when this process runs
    /// tests; nil in the app.
    static func testProcessHome(
        name: String = ProcessInfo.processInfo.processName, bundles: [String] = Bundle.allBundles.map(\.bundlePath)
    ) -> String? {
        isTestProcess(name: name, bundles: bundles) ? accountHome() : nil
    }

    static func isTestProcess(name: String, bundles: [String]) -> Bool {
        [["xctest", "swiftpm-testing-helper"].contains(name), bundles.contains { $0.hasSuffix(".xctest") }].contains(true)
    }

    static func accountHome() -> String? {
        getpwuid(getuid()).flatMap { $0.pointee.pw_dir.map { String(cString: $0) } }
    }

    // MARK: - Files

    static func sha256(_ data: Data?) -> String? {
        data.map(sha256Hex)
    }

    /// Lowercase hex SHA-256 of `data`.
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The bytes and permission bits of the regular file at `path`, opened without following
    /// a link; nil when there is none, it is not a regular file, or it is over `maxBytes`.
    static func readRegular(_ path: String, maxBytes: Int) -> (data: Data, mode: mode_t)? {
        let descriptor = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= off_t(maxBytes) else {
            return nil
        }
        let data = (try? FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).readToEnd()) ?? Data()
        return (data, info.st_mode & 0o7777)
    }

    /// Writes `data` to a new temporary sibling of `path` with `mode`, flushes it and
    /// renames it over `path`; a file already there keeps its owner and group. False when
    /// any step fails; the sibling is then removed.
    static func replace(_ path: String, with data: Data, mode: mode_t) -> Bool {
        let url = URL(fileURLWithPath: path)
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent("." + url.lastPathComponent + ".octopod-" + UUID().uuidString.prefix(8).lowercased() + ".tmp").path
        var existing = stat()
        let owner = lstat(path, &existing) == 0 ? (existing.st_uid, existing.st_gid) : nil
        let descriptor = Darwin.open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return false }
        // The file keeps its owner and group; a file this user cannot give them to is not written.
        let owned = owner.map { fchown(descriptor, $0.0, $0.1) == 0 } ?? true
        let written = owned && fchmod(descriptor, mode) == 0 && writeAll(data, to: descriptor) && fsync(descriptor) == 0
        close(descriptor)
        guard written, rename(temporary, path) == 0 else {
            unlink(temporary)
            return false
        }
        return true
    }

    static func writeAll(_ data: Data, to descriptor: Int32) -> Bool {
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }
}

import CryptoKit
import Darwin
import Foundation

/// Writes a config change the user clicked (spec §15.4). All files or none:
///
/// 1. every file must still be what the diff was made from (its SHA-256), checked before
///    anything is written;
/// 2. every backup is written first, then the folder's record (`ConfigBackups`);
/// 3. each file is written to a temporary sibling and renamed over it, with the mode the
///    file had (a new file: 644, or 755 when it is executable);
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
        for (index, change) in changes.enumerated() where !Self.replace(change.path, with: change.new, mode: change.mode) {
            restore(changes.prefix(index))
            backups.remove(folder)
            throw .writeFailed(change.wire.displayPath)
        }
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

    /// Restores each file still exactly as the change wrote it (its `newSHA256`): the backup
    /// is written back, a file the change made is removed. Returns the files left alone
    /// because they changed since. Undoing twice is refused by the caller (the record).
    func undo(_ changes: [PlannedChange], backups: ConfigBackups, folder: URL) throws(Failure) -> [String] {
        try refuseGuarded(changes)
        var skipped: [String] = []
        for (index, change) in changes.enumerated() {
            let current = Self.readRegular(change.path, maxBytes: ConfigChangePolicy.maxBytes)
            guard let current, Self.sha256(current.data) == change.wire.newSHA256 else {
                skipped.append(change.wire.displayPath)
                continue
            }
            if change.wire.isNew {
                guard unlink(change.path) == 0 else { throw .writeFailed(change.wire.displayPath) }
            } else {
                guard let old = backups.read(named: Self.backupName(index, change), in: folder) else { throw .backupFailed }
                guard Self.replace(change.path, with: old, mode: current.mode) else { throw .writeFailed(change.wire.displayPath) }
            }
        }
        return skipped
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
    static func testProcessHome() -> String? {
        guard isTestProcess(name: ProcessInfo.processInfo.processName, bundles: Bundle.allBundles.map(\.bundlePath)) else {
            return nil
        }
        return accountHome()
    }

    static func isTestProcess(name: String, bundles: [String]) -> Bool {
        [["xctest", "swiftpm-testing-helper"].contains(name), bundles.contains { $0.hasSuffix(".xctest") }].contains(true)
    }

    static func accountHome() -> String? {
        getpwuid(getuid()).flatMap { $0.pointee.pw_dir.map { String(cString: $0) } }
    }

    // MARK: - Files

    static func sha256(_ data: Data?) -> String? {
        data.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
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
    /// renames it over `path`. False when any step fails; the sibling is then removed.
    static func replace(_ path: String, with data: Data, mode: mode_t) -> Bool {
        let url = URL(fileURLWithPath: path)
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent("." + url.lastPathComponent + ".octopod-" + UUID().uuidString.prefix(8).lowercased() + ".tmp").path
        let descriptor = Darwin.open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return false }
        let written = fchmod(descriptor, mode) == 0 && writeAll(data, to: descriptor) && fsync(descriptor) == 0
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

import Darwin
import Foundation

/// Files the host replaces in place: its copy of `mc-relay` and the tmux configuration. Each
/// is written to a temporary file in the same directory and renamed over the target, so a
/// reader never sees half a file.
extension HostPaths {
    static let maxHelperBytes = 64 << 20

    /// Copies `source` (the bundle's `mc-relay`) to `installedRelay`, mode 0755, inside a
    /// 0700 directory of ours. sshd runs it for the app's key: the `authorized_keys` line
    /// names this copy, so it keeps working when the app bundle moves or updates. Skips the
    /// copy when the installed file is already identical. Refuses a symlink, a directory or
    /// another user's file at that path. Returns whether it copied.
    @discardableResult
    public func installRelay(from source: URL) throws -> Bool {
        try install(source, at: installedRelay.path)
    }

    /// What `installRelayFailingClosed(from:)` did.
    public enum RelayInstall: Equatable, Sendable {
        case installed, unchanged
        /// It could not install (`reason`) and removed the copy that was there, if any: the
        /// app's key reaches nothing until a later start installs it.
        case removedStale(reason: String)
        /// It could neither install nor remove what is at the path.
        case failed(reason: String)
    }

    /// Installs `source` as `installRelay(from:)` does. When there is no source, or the
    /// install fails, it removes the installed copy rather than leave an older relay serving
    /// the app's key (fail closed, SEC4): the host then honours no relay hello, since none
    /// comes from the installed binary.
    public func installRelayFailingClosed(from source: URL?) -> RelayInstall {
        let reason: String
        if let source, FileManager.default.isExecutableFile(atPath: source.path) {
            do {
                return try installRelay(from: source) ? .installed : .unchanged
            } catch {
                reason = "\(error)"
            }
        } else {
            reason = "the app holds no mc-relay"
        }
        guard unlink(installedRelay.path) == 0 || errno == ENOENT else { return .failed(reason: reason) }
        return .removedStale(reason: reason)
    }

    /// Writes `TmuxLockdown.config` to `tmuxConfig`, mode 0600, replacing whatever is there
    /// when it differs (so an edited file never survives a start). Refuses a symlink, a
    /// directory or another user's file at that path. Returns whether it wrote.
    @discardableResult
    public func installTmuxConfig() throws -> Bool {
        let data = Data(TmuxLockdown.config.utf8)
        if let existing = try Self.existingFile(tmuxConfig.path), existing.data == data, existing.mode == 0o600 {
            return false
        }
        try Self.replaceAtomically(data, at: tmuxConfig.path, mode: 0o600)
        return true
    }

    private func install(_ source: URL, at target: String) throws -> Bool {
        try Self.secureDirectory(binDir.path)
        let data = try Self.readSource(source)
        if let existing = try Self.existingFile(target), existing.data == data, existing.mode == 0o755 {
            return false
        }
        try Self.replaceAtomically(data, at: target, mode: 0o755)
        return true
    }

    static func readSource(_ url: URL) throws -> Data {
        let handle = try? FileHandle(forReadingFrom: url)
        defer { try? handle?.close() }
        guard let data = try? handle?.read(upToCount: maxHelperBytes + 1), data.count <= maxHelperBytes else {
            throw HostPathsError.unreadableSource(url.path)
        }
        return data
    }

    /// Nil when nothing is at `path`. Anything but a readable regular file of ours is refused.
    static func existingFile(_ path: String) throws -> (data: Data, mode: mode_t)? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              let data = FileManager.default.contents(atPath: path)
        else { throw HostPathsError.refusedFile(path) }
        return (data, info.st_mode & 0o7777)
    }

    /// Writes `<path>.tmp` (never following a symlink), sets `mode`, syncs and renames it
    /// over `path`. A leftover temporary file from a crash is removed first.
    static func replaceAtomically(_ data: Data, at path: String, mode: mode_t) throws {
        let temp = path + ".tmp"
        unlink(temp)
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HostPathsError.writeFailed(temp) }
        do {
            defer { close(fd) }
            try writeAll(data, fd: fd, path: temp)
            guard fchmod(fd, mode) == 0, fsync(fd) == 0, rename(temp, path) == 0 else {
                throw HostPathsError.writeFailed(path)
            }
        } catch {
            unlink(temp)
            throw error
        }
    }
}

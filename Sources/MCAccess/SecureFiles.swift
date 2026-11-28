import Darwin
import Foundation

public enum AccessError: Error, Equatable, Sendable {
    /// The directory could not be created, is not a real directory of ours, or is open to others.
    case insecureDirectory(String)
    /// Something other than a regular file of ours is at the path (a symlink, a directory,
    /// another user's file); it is left alone.
    case refusedFile(String)
    case writeFailed(String)
    /// A helper (`ssh-keygen`, `ssh-keyscan`, `ssh -G`) failed; the text is safe to show.
    case toolFailed(String)
    /// A key, host, path or pattern that must not be written into an ssh file.
    case invalid(String)

    public var message: String {
        switch self {
        case .insecureDirectory(let path): "\(path) must be a private folder owned by you."
        case .refusedFile(let path): "\(path) is not a regular file owned by you, so it was left alone."
        case .writeFailed(let path): "Couldn’t write \(path)."
        case .toolFailed(let text), .invalid(let text): text
        }
    }
}

/// File primitives for the ssh material the app owns: private directories, files that are
/// only ever regular files of ours, and atomic replacement. Nothing follows a symlink.
enum SecureFiles {
    /// Creates `path` with mode 0700, or checks an existing one: a real directory, ours,
    /// and with no access for group or others beyond `allowedMode`.
    static func privateDirectory(_ path: String, allowedMode: mode_t = 0o700) throws(AccessError) {
        var info = stat()
        if lstat(path, &info) != 0 {
            guard mkdir(path, 0o700) == 0, chmod(path, 0o700) == 0, lstat(path, &info) == 0 else {
                throw .insecureDirectory(path)
            }
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o777 & ~allowedMode == 0 else {
            throw .insecureDirectory(path)
        }
    }

    /// Nil when nothing is at `path`. Anything but a readable regular file of ours is refused.
    static func regularFile(_ path: String) throws(AccessError) -> (data: Data, mode: mode_t)? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              let data = FileManager.default.contents(atPath: path)
        else { throw .refusedFile(path) }
        return (data, info.st_mode & 0o7777)
    }

    /// Writes `<path>.mc-tmp` (never following a symlink), sets `mode`, syncs and renames it
    /// over `path`, so a reader (sshd) never sees half a file.
    static func replace(_ data: Data, at path: String, mode: mode_t) throws(AccessError) {
        let temp = path + ".mc-tmp"
        unlink(temp)
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw .writeFailed(path) }
        defer { close(fd) }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == data.count, fchmod(fd, mode) == 0, fsync(fd) == 0, rename(temp, path) == 0 else {
            unlink(temp)
            throw .writeFailed(path)
        }
    }
}

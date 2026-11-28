import Darwin
import Foundation

public enum HostLockError: Error, Equatable, Sendable {
    /// Another host holds the lock on this folder.
    case alreadyRunning
    /// The lock file could not be opened, is not ours, or could not be locked.
    case failed(String)
}

/// An exclusive `flock` on a file in the host folder, held for as long as this object lives.
/// It is taken before the store or tmux is touched, so a second instance on the same folder
/// stops before it can change the running host's state. The kernel drops it if the process dies.
public final class HostLock: Sendable {
    private let fd: Int32

    private init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        close(fd)
    }

    /// Opens (creating 0600 if needed, never following a symlink) and locks `url`.
    public static func acquire(at url: URL) throws(HostLockError) -> HostLock {
        let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw .failed("cannot open \(url.path)") }
        let lock = HostLock(fd: fd)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
            throw .failed("\(url.path) is not a regular file owned by this user")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw lockFailure(errno, path: url.path) }
        return lock
    }

    /// `EWOULDBLOCK` means another holder; anything else is a plain failure.
    static func lockFailure(_ code: Int32, path: String) -> HostLockError {
        code == EWOULDBLOCK ? .alreadyRunning : .failed("cannot lock \(path)")
    }
}

import Darwin
import Foundation

/// The lock on a broker socket's path: `.<socket name>.lock` beside the socket, in the
/// brokers' folder.
///
/// Two sessions whose ids share their first 12 hex digits share a socket path but not a
/// folder, so their `broker.lock`s do not keep them apart. A broker holds this lock from its
/// stale check for as long as its socket listens (`BrokerServer.start` to `stop`). A probe
/// cannot tell a live socket from a dead one on its own: one between `bind` and `listen`, or
/// one whose listen backlog is full, refuses a connect with `ECONNREFUSED` just as a dead
/// one does. So a socket file is removed only by a process that holds this lock right then
/// (`BrokerServer.removeStale`, `SafeRemover.removeSocket`), and housekeeping judges a socket
/// dead only while the lock is free (`isFree`).
///
/// Housekeeping removes a lock file only while it holds that lock and no socket is at the
/// path (`removeUnused`), so lock files do not pile up. A broker that locked a file which was
/// removed meanwhile sees that the path no longer names it, and starts again on the new file:
/// every holder always holds the one file the path names.
final class SocketPathLock: Sendable {
    /// How often a held lock is tried before the path counts as taken: about 2 s with `pause`.
    static let attempts = 200
    static let pause: useconds_t = 10_000

    private let descriptor: Int32

    private init(_ descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        close(descriptor)
    }

    /// `<folder>/.<socket name>.lock`.
    static func path(forSocket socket: String) -> String {
        let url = URL(fileURLWithPath: socket)
        return url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".lock").path
    }

    /// Takes the lock of `socket`'s path. Waits while another process holds it (a broker binds
    /// for a moment, housekeeping removes in a moment), and after `attempts` tries the path is
    /// `.alreadyRunning`. A lock path that is not a regular file of this user is `.occupied`;
    /// a lock file that cannot be made keeps the `errno` of `open`. `afterOpen` runs between
    /// the open and the lock (a test stands housekeeping in there).
    static func claim(
        socket: String, attempts: Int = attempts, afterOpen: () -> Void = {}
    ) throws(BrokerSocketError) -> SocketPathLock {
        // A path that is no socket's is refused before anything is made next to it.
        _ = try BrokerSocket.withAddress(socket) { _, _ in 0 }
        let lockPath = path(forSocket: socket)
        var left = attempts
        while left > 0 {
            left -= 1
            let lock = SocketPathLock(try BrokerSocket.check(open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600), "open"))
            guard lock.isRegularFileOfOurs else { throw .occupied }
            afterOpen()
            guard flock(lock.descriptor, LOCK_EX | LOCK_NB) == 0 else {
                usleep(pause)
                continue
            }
            // Removed (and perhaps made again) since it was opened: lock the file there now.
            if lock.isNamed(by: lockPath) { return lock }
        }
        throw .alreadyRunning
    }

    /// Removes the lock file of `socket` when nothing uses it: the lock is free, it is held
    /// here while no socket is at `socket`, and the path still names the locked file. True
    /// when it was removed.
    @discardableResult
    static func removeUnused(socket: String) -> Bool {
        let lockPath = path(forSocket: socket)
        let opened = open(lockPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard opened >= 0 else { return false }
        let lock = SocketPathLock(opened)
        var info = stat()
        // (A broker binds only while it holds the lock: no socket can appear while it is held here.)
        guard lock.isRegularFileOfOurs, flock(lock.descriptor, LOCK_EX | LOCK_NB) == 0,
              lstat(socket, &info) != 0, errno == ENOENT, lock.isNamed(by: lockPath)
        else { return false }
        return unlink(lockPath) == 0
    }

    /// Removes the lock file this lock holds when no socket is at `socket` (its holder removed
    /// it, or there was none), and only while the path still names the locked file. A broker
    /// waiting for the lock then finds the path no longer names its file, and starts again on
    /// a new one.
    func removeFileIfUnused(socket: String) {
        let lockPath = Self.path(forSocket: socket)
        var info = stat()
        if lstat(socket, &info) != 0, errno == ENOENT, isNamed(by: lockPath) { unlink(lockPath) }
    }

    /// Whether no process holds the lock of `socket`'s path right now: there is no lock file,
    /// or it is a regular file of this user that could be locked here. A lock path that is
    /// anything else counts as held. A broker of this build holds its path's lock for as long
    /// as its socket listens, so a held lock means "someone may listen", whatever a probe says.
    static func isFree(socket: String) -> Bool {
        let opened = open(path(forSocket: socket), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard opened >= 0 else { return errno == ENOENT }
        let lock = SocketPathLock(opened)
        return lock.isRegularFileOfOurs && flock(lock.descriptor, LOCK_EX | LOCK_NB) == 0
    }

    /// The lock file names of sockets in a listing of the brokers' folder, as socket names.
    static func socketNames(locked names: [String]) -> [String] {
        names.compactMap { name in
            guard name.hasPrefix("."), name.hasSuffix(".lock") else { return nil }
            let socket = String(name.dropFirst().dropLast(".lock".count))
            return OwnedCaches.isSocketName(socket) ? socket : nil
        }
    }

    private var isRegularFileOfOurs: Bool {
        var info = stat()
        return fstat(descriptor, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid()
    }

    /// Whether `path` is the very file this lock has open.
    private func isNamed(by path: String) -> Bool {
        var open = stat()
        var named = stat()
        return fstat(descriptor, &open) == 0 && lstat(path, &named) == 0 && open.st_dev == named.st_dev && open.st_ino == named.st_ino
    }
}

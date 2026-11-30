import Darwin
import Foundation

public enum SSHControlDirectoryError: Error, Equatable, Sendable {
    /// No candidate is a plain, short absolute path (see `SSHControlDirectory.isUsable`).
    case noUsablePath
    /// The directory exists but is a symlink, not a directory, another user's, or open to
    /// others even after `chmod 0700`.
    case unsafe(String)
    /// Creating or inspecting the directory failed with this `errno`.
    case system(String, Int32)
}

/// The private directory that holds OpenSSH's multiplexing sockets (`ControlPath`).
///
/// Anyone who can connect to a master's socket rides its authenticated connection, so the
/// directory must be a real directory owned by this user with mode 0700. It is created that
/// way when missing and refused otherwise; `ControlPath` never points anywhere else.
public struct SSHControlDirectory: Sendable, Equatable {
    /// `sun_path` holds 104 bytes including the terminating NUL.
    static let socketPathLimit = 103
    /// What the app key's sockets are named with, in front of `%C`.
    static let appKeyPrefix = "k-"
    /// What the control channel's sockets are named with: after the key's prefix, if any.
    static let controlChannelPrefix = "c-"
    /// `%C` expands to 40 hex characters; while binding, ssh appends a 17-character suffix.
    /// The longest name has both prefixes.
    static let expandedNameLength = 1 + appKeyPrefix.utf8.count + controlChannelPrefix.utf8.count + 40 + 17
    /// ssh's config parser splits on spaces and expands `%`, so only these characters pass.
    private static let pathScalars = Set(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-".unicodeScalars)

    /// The validated directory, without a trailing slash.
    public let path: String

    /// The `ControlPath` value: one socket per local user, host, port and remote user.
    public var controlPath: String { path + "/%C" }

    /// The `ControlPath` of connections made with the app's own key (`SSHOptions.controlPath`).
    public var appKeyControlPath: String { controlPath(appKey: true, controlChannel: false) }

    /// The `ControlPath` of one master: each key has its own, and for each key the control
    /// channel has its own (`SSHOptions.Channel`). The four names never collide.
    public func controlPath(appKey: Bool, controlChannel: Bool) -> String {
        path + "/" + (appKey ? Self.appKeyPrefix : "") + (controlChannel ? Self.controlChannelPrefix : "") + "%C"
    }

    private init(validated path: String) {
        self.path = path
    }

    /// Where the sockets go: the user's caches, else a per-user directory in `/tmp` when the
    /// home path is too long for a socket path.
    public static func standardCandidates(home: String = NSHomeDirectory(), uid: uid_t = getuid()) -> [String] {
        [home + "/Library/Caches/mc-ssh", "/private/tmp/mc-ssh-\(uid)"]
    }

    /// The first usable candidate, created (0700) if missing and validated. A candidate whose
    /// path is unusable is skipped; one that exists but is unsafe stops the search, since
    /// someone may be interfering.
    public static func prepare(
        candidates: [String] = standardCandidates(),
        owner: uid_t = getuid(),
        changeMode: (String, mode_t) -> Int32 = { Darwin.chmod($0, $1) }
    ) throws(SSHControlDirectoryError) -> SSHControlDirectory {
        guard let path = candidates.first(where: isUsable) else { throw .noUsablePath }
        try ensure(path, owner: owner, changeMode: changeMode)
        return SSHControlDirectory(validated: path)
    }

    /// Absolute, plain characters only, no `..`, and short enough for every socket ssh binds.
    static func isUsable(_ path: String) -> Bool {
        path.hasPrefix("/")
            && !path.hasSuffix("/")
            && !path.split(separator: "/").contains("..")
            && path.unicodeScalars.allSatisfy(pathScalars.contains)
            && path.utf8.count + expandedNameLength <= socketPathLimit
    }

    private static func ensure(
        _ path: String,
        owner: uid_t,
        changeMode: (String, mode_t) -> Int32
    ) throws(SSHControlDirectoryError) {
        var info = stat()
        if lstat(path, &info) != 0 {
            guard errno == ENOENT, mkdir(path, 0o700) == 0, lstat(path, &info) == 0 else {
                throw .system(path, errno)
            }
        }
        // lstat never follows a symlink, so a planted link is not a directory here.
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == owner else { throw .unsafe(path) }
        if info.st_mode & 0o077 != 0 {
            // Ours but too open (an older build, or a umask): tighten it or refuse it.
            guard changeMode(path, 0o700) == 0 else { throw .unsafe(path) }
        }
    }

    /// The socket name ssh gives `%C`: 40 lowercase hex characters (SHA-1 of the local host,
    /// host, port and user). The name ssh binds first has a temporary suffix, so never matches.
    static let connectionHashLength = 40
    /// What ssh writes when a socket file is there but no master listens on it.
    static let refusedPrefix = "Control socket connect("
    static let refusedSuffix = "): Connection refused"

    /// Removes the socket of the master behind `controlPath` (one of this directory's
    /// `controlPath(appKey:controlChannel:)` values) when ssh's `stderr` from `ssh -O …` on
    /// it says the connect was refused, and only if all of these hold now:
    /// - the path ssh names is exactly `expandedPath`, that master's `ControlPath` as
    ///   `ssh -G` expands it (`SSHControlPathQuery`), and has that master's shape: this
    ///   directory, the master's prefix, then exactly 40 lowercase hex characters (never
    ///   ssh's temporary name, another key's, channel's or host's master, or a file elsewhere);
    /// - it is a socket owned by `owner` (`lstat`, so never through a symlink);
    /// - a connect to it is refused (`ECONNREFUSED`): no master answers. A live master whose
    ///   mux backlog is full refuses the same way (Darwin), so its socket is removed too; that
    ///   master then keeps running until `ControlPersist` ends;
    /// - it is still the same file (device and inode) when it is unlinked.
    /// Anything else, a live master included, is left alone. Returns whether it removed one.
    @discardableResult
    public func removeDeadSocket(
        reportedBy stderr: String?, expandedPath: String?, controlPath: String, owner: uid_t = getuid()
    ) -> Bool {
        removeDeadSocket(reportedBy: stderr, expandedPath: expandedPath, controlPath: controlPath, owner: owner) {
            Self.connectError($0)
        }
    }

    /// `removeDeadSocket`, with `connect` as its connect check (`connectError`): a test's
    /// stands in to change the file between the checks.
    func removeDeadSocket(
        reportedBy stderr: String?, expandedPath: String?, controlPath: String, owner: uid_t, connect: (String) -> Int32
    ) -> Bool {
        guard let reported = stderr.flatMap(Self.refusedSocket), reported == expandedPath,
              isOwnSocket(reported, controlPath: controlPath) else { return false }
        var before = stat()
        guard lstat(reported, &before) == 0, before.st_mode & S_IFMT == S_IFSOCK, before.st_uid == owner,
              connect(reported) == ECONNREFUSED else { return false }
        var now = stat()
        guard lstat(reported, &now) == 0, now.st_dev == before.st_dev, now.st_ino == before.st_ino else { return false }
        return unlink(reported) == 0
    }

    /// The path in ssh's "Control socket connect(<path>): Connection refused", if any.
    static func refusedSocket(in stderr: String) -> String? {
        guard let start = stderr.range(of: refusedPrefix),
              let end = stderr.range(of: refusedSuffix, range: start.upperBound..<stderr.endIndex) else { return nil }
        return String(stderr[start.upperBound..<end.lowerBound])
    }

    /// Whether `file` is `controlPath` with `%C` expanded: nothing else in the directory.
    func isOwnSocket(_ file: String, controlPath: String) -> Bool {
        let folder = path + "/"
        guard controlPath.hasPrefix(folder), controlPath.hasSuffix("%C"), file.hasPrefix(folder) else { return false }
        let prefix = controlPath.dropFirst(folder.count).dropLast(2)
        let name = file.dropFirst(folder.count)
        guard name.hasPrefix(prefix) else { return false }
        let hash = name.dropFirst(prefix.count).utf8
        return hash.count == Self.connectionHashLength
            && hash.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// `errno` from connecting to the socket at `file`, or 0 when something accepted.
    static func connectError(_ file: String, makeSocket: () -> Int32 = { socket(AF_UNIX, SOCK_STREAM, 0) }) -> Int32 {
        let fd = makeSocket()
        guard fd >= 0 else { return errno }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(file.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return ENAMETOOLONG }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return result == 0 ? 0 : errno
    }
}

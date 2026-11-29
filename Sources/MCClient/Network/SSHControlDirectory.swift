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

    /// Removes sockets left in the directory (by a master that died without cleaning up).
    /// Only sockets are touched; anything else is left alone.
    public func removeStaleSockets() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        for name in names {
            let file = path + "/" + name
            var info = stat()
            if lstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK {
                unlink(file)
            }
        }
    }
}

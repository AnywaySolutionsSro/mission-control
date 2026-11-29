import Darwin
import Foundation

public enum HostPathsError: Error, Equatable, Sendable {
    /// The directory could not be created, is not a real directory, is not ours, or is not 0700.
    case insecureDirectory(String)
    /// A session id that cannot safely name a file.
    case invalidSessionId
    /// The file could not be created (it may already exist) or fully written.
    case writeFailed(String)
    /// Something other than a regular file of ours is in the way (a symlink, a directory,
    /// another user's file); it is left alone.
    case refusedFile(String)
    /// The helper to install could not be read.
    case unreadableSource(String)
}

/// Where the host keeps its sockets, database, config and per-session settings.
public struct HostPaths: Sendable, Equatable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public var controlSocket: URL { root.appendingPathComponent("control.sock") }
    public var hookSocket: URL { root.appendingPathComponent("hook.sock") }
    public var database: URL { root.appendingPathComponent("mission-control.sqlite") }
    public var settingsDir: URL { root.appendingPathComponent("settings") }
    public var config: URL { root.appendingPathComponent("config.json") }
    /// The host's own copy of helper binaries, independent of where the app bundle is.
    public var binDir: URL { root.appendingPathComponent("bin") }
    /// The `mc-hook` every session's settings run (`installHook(from:)`).
    public var installedHook: URL { binDir.appendingPathComponent("mc-hook") }
    /// The `mc-relay` the app key's `authorized_keys` line runs (`installRelay(from:)`).
    public var installedRelay: URL { binDir.appendingPathComponent("mc-relay") }
    /// What the app's tmux server is started with (`TmuxLockdown`, `installTmuxConfig()`).
    public var tmuxConfig: URL { root.appendingPathComponent("tmux.conf") }
    /// Project logos, one PNG per project (`ProjectLogoStore`).
    public var logosDir: URL { root.appendingPathComponent("logos") }
    /// Locked by the running host (`HostLock`).
    public var lock: URL { root.appendingPathComponent("host.lock") }
    /// The host's own log files (`RotatingLogFile`), created 0700 on first write.
    public var logsDir: URL { root.appendingPathComponent("logs") }
    /// The doctor's hook tests run in a new empty folder below it, removed afterwards
    /// (`HookTestRunner`), never in a project.
    public var hookTestsDir: URL { root.appendingPathComponent("hook-tests") }

    /// `~/Library/Application Support/Octopod`. Never moves anything: the app's entry point
    /// moves the pre-rename `MissionControl` folder first (`DataFolderMigration`).
    public static func standard() -> HostPaths {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return HostPaths(root: DataFolderMigration.currentFolder(in: support))
    }

    /// Creates the root and settings directories 0700, or checks that existing ones are real
    /// directories owned by this user with mode 0700. Existing directories are never modified.
    public func prepare() throws {
        try Self.secureDirectory(root.path)
        try Self.secureDirectory(settingsDir.path)
    }

    static func secureDirectory(_ path: String) throws {
        var info = stat()
        if lstat(path, &info) != 0 {
            guard mkdir(path, 0o700) == 0, chmod(path, 0o700) == 0, lstat(path, &info) == 0 else {
                throw HostPathsError.insecureDirectory(path)
            }
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o777 == 0o700 else {
            throw HostPathsError.insecureDirectory(path)
        }
    }

    private static let maxSessionIdBytes = 128

    func settingsURL(sessionId: String) throws -> URL {
        let allowed = sessionId.utf8.allSatisfy { byte in
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
                || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                || byte == UInt8(ascii: "-")
        }
        guard allowed, (1...Self.maxSessionIdBytes).contains(sessionId.utf8.count) else {
            throw HostPathsError.invalidSessionId
        }
        return settingsDir.appendingPathComponent(sessionId + ".json")
    }

    /// Writes a new settings file (mode 0600) inside the checked settings directory. Never
    /// follows a symlink or replaces an existing file. After a failure the caller removes
    /// any partial file with `removeSettings(sessionId:)`.
    public func writeSettings(_ data: Data, sessionId: String) throws -> URL {
        let url = try settingsURL(sessionId: sessionId)
        try Self.secureDirectory(settingsDir.path)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HostPathsError.writeFailed(url.path) }
        defer { close(fd) }
        try Self.writeAll(data, fd: fd, path: url.path)
        return url
    }

    /// Removes a session's settings file if it exists.
    public func removeSettings(sessionId: String) {
        guard let url = try? settingsURL(sessionId: sessionId) else { return }
        unlink(url.path)
    }

    static func writeAll(
        _ data: Data,
        fd: Int32,
        path: String,
        write: (Int32, UnsafeRawPointer, Int) -> Int = { Darwin.write($0, $1, $2) }
    ) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(fd, raw.baseAddress! + offset, raw.count - offset)
                guard written > 0 else { throw HostPathsError.writeFailed(path) }
                offset += written
            }
        }
    }
}

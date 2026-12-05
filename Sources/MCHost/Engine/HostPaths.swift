import Darwin
import Foundation

public enum HostPathsError: Error, Equatable, Sendable {
    /// The directory could not be created, is not a real directory, is not ours, or is not 0700.
    case insecureDirectory(String)
    /// A session id that cannot safely name a file or folder.
    case invalidSessionId
    /// The file could not be created (it may already exist) or fully written.
    case writeFailed(String)
    /// Something other than a regular file of ours is in the way (a symlink, a directory,
    /// another user's file); it is left alone.
    case refusedFile(String)
    /// The helper to install could not be read.
    case unreadableSource(String)
}

/// Where the host keeps its socket, database, config, helpers and logs.
public struct HostPaths: Sendable, Equatable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public var controlSocket: URL { root.appendingPathComponent("control.sock") }
    public var database: URL { root.appendingPathComponent("mission-control.sqlite") }
    public var config: URL { root.appendingPathComponent("config.json") }
    /// The host's own copy of helper binaries, independent of where the app bundle is.
    public var binDir: URL { root.appendingPathComponent("bin") }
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
    /// The empty folder the usage probes run in (`HostEngine+UsageProbe`): no project's
    /// settings or MCP servers are found there, and whatever an agent writes for it lands here.
    public var usageProbeDir: URL { root.appendingPathComponent("usage-probe") }
    /// The empty folder the agents' CLIs run in for the user's own MCP servers, so that no
    /// project's servers are listed with them (`HostEngine+Mcp`). Created 0700.
    public var mcpDir: URL { root.appendingPathComponent("mcp") }

    /// `~/Library/Application Support/Octopod`. Never moves anything: the app's entry point
    /// moves the pre-rename `MissionControl` folder first (`DataFolderMigration`).
    public static func standard() -> HostPaths {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return HostPaths(root: DataFolderMigration.currentFolder(in: support))
    }

    /// Creates the root directory 0700, or checks that an existing one is a real directory
    /// owned by this user with mode 0700. An existing directory is never modified.
    public func prepare() throws {
        try Self.secureDirectory(root.path)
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

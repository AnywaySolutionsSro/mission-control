import Darwin
import Foundation

/// Settings files left behind by sessions the store no longer knows (a crash between
/// writing the file and storing the session, or a database reset).
extension HostPaths {
    static let settingsSuffix = ".json"

    /// Deletes `<id>.json` files in the settings directory whose id is not in `keeping`.
    /// Only regular files of ours with a valid session id are touched: symlinks (never
    /// followed), directories, other users' files and other names are left alone.
    /// Returns the ids whose files were deleted, sorted.
    public func removeOrphanSettings(keeping: Set<String>) throws -> [String] {
        try Self.secureDirectory(settingsDir.path)
        let names = try FileManager.default.contentsOfDirectory(atPath: settingsDir.path)
        return names.sorted().compactMap { name in
            guard name.hasSuffix(Self.settingsSuffix) else { return nil }
            let id = String(name.dropLast(Self.settingsSuffix.count))
            guard !keeping.contains(id), let url = try? settingsURL(sessionId: id),
                  Self.isOwnRegularFile(url.path), unlink(url.path) == 0
            else { return nil }
            return id
        }
    }

    static func isOwnRegularFile(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid()
    }
}

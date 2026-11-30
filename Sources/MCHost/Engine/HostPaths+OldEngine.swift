import Darwin
import Foundation

/// What the terminal engine of earlier builds left in the data folder: each session's hook
/// settings (`settings/<id>.json`), the hook socket (`hook.sock`) and the copy of `mc-hook`
/// those settings ran (`bin/mc-hook`). Nothing uses them any more. They are removed at the
/// host's start: only this user's own files of the expected kind go, never through a
/// symlink, and nothing outside the data folder is touched.
extension HostPaths {
    static let oldSettingsName = "settings"
    static let oldSettingsSuffix = ".json"
    static let oldHookSocketName = "hook.sock"
    static let oldHookName = "mc-hook"

    /// Removes the old engine's files, and the settings folder once it is empty. A settings
    /// folder that is a symlink or not a folder is left alone with all it holds; so is any
    /// entry in it that is not this user's regular `.json` file. Returns the paths removed,
    /// relative to `root`, sorted.
    public func removeOldEngineFiles() -> [String] {
        var removed = removeOldSettings()
        if Self.removeOwn(root.appendingPathComponent(Self.oldHookSocketName).path, kind: S_IFSOCK) {
            removed.append(Self.oldHookSocketName)
        }
        if Self.removeOwn(binDir.appendingPathComponent(Self.oldHookName).path, kind: S_IFREG) {
            removed.append(binDir.lastPathComponent + "/" + Self.oldHookName)
        }
        return removed.sorted()
    }

    /// The settings folder is opened once, never through a symlink: every entry is looked
    /// at and removed relative to it, whatever happens to its path meanwhile.
    private func removeOldSettings() -> [String] {
        let settings = root.appendingPathComponent(Self.oldSettingsName).path
        let folder = open(settings, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return [] }
        defer { close(folder) }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: settings)) ?? []
        var removed = names.sorted().filter { $0.hasSuffix(Self.oldSettingsSuffix) && Self.removeOwn($0, in: folder) }
            .map { Self.oldSettingsName + "/" + $0 }
        if rmdir(settings) == 0 { removed.append(Self.oldSettingsName) }
        return removed
    }

    /// Unlinks `path` when it is this user's and of `kind`. A symlink is never followed.
    static func removeOwn(_ path: String, kind: mode_t) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == kind && info.st_uid == getuid() && unlink(path) == 0
    }

    /// Unlinks the entry `name` of the open folder `folder` when it is this user's regular
    /// file. A symlink is never followed.
    private static func removeOwn(_ name: String, in folder: Int32) -> Bool {
        var info = stat()
        return fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_mode & S_IFMT == S_IFREG
            && info.st_uid == getuid() && unlinkat(folder, name, 0) == 0
    }
}

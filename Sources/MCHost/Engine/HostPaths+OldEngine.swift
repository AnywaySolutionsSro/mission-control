import Darwin
import Foundation

/// What the terminal engine of earlier builds left in the data folder: each session's hook
/// settings (`settings/<id>.json`), the hook socket (`hook.sock`) and the copy of `mc-hook`
/// those settings ran (`bin/mc-hook`). Octopod no longer uses them; a terminal session of the
/// old engine that still runs may name the removed hook in its settings, and then gets no
/// answer from it (what its agent does then is the agent's own behaviour). They are removed
/// at the host's start: only this user's own files of the expected kind go, never through a
/// symlink, and nothing outside the data folder is touched.
extension HostPaths {
    static let oldSettingsName = "settings"
    static let oldSettingsSuffix = ".json"
    static let oldHookSocketName = "hook.sock"
    static let oldHookName = "mc-hook"

    /// Removes the old engine's files, and the settings folder once it is empty. A folder
    /// (the root, `settings`, `bin`) is opened once with `O_NOFOLLOW`, and every entry is
    /// looked at and removed relative to it, whatever happens to its path meanwhile: a
    /// folder that is a symlink is left alone with all it holds, and so is an entry that is
    /// not this user's file of the expected kind. Returns the paths removed, relative to
    /// `root`, sorted.
    public func removeOldEngineFiles() -> [String] {
        var removed: [String] = []
        Self.withFolder(root.path) { rootFolder in
            Self.withFolder(Self.oldSettingsName, in: rootFolder) { settings in
                removed += Self.names(in: settings).filter { $0.hasSuffix(Self.oldSettingsSuffix) }
                    .filter { Self.removeOwn($0, kind: S_IFREG, in: settings) }
                    .map { Self.oldSettingsName + "/" + $0 }
            }
            if unlinkat(rootFolder, Self.oldSettingsName, AT_REMOVEDIR) == 0 { removed.append(Self.oldSettingsName) }
            if Self.removeOwn(Self.oldHookSocketName, kind: S_IFSOCK, in: rootFolder) { removed.append(Self.oldHookSocketName) }
            Self.withFolder(binDir.lastPathComponent, in: rootFolder) { bin in
                if Self.removeOwn(Self.oldHookName, kind: S_IFREG, in: bin) {
                    removed.append(binDir.lastPathComponent + "/" + Self.oldHookName)
                }
            }
        }
        return removed.sorted()
    }

    /// Runs `body` with the folder `name` (relative to `parent`, or absolute without one)
    /// open, never through a symlink; does nothing when it cannot be opened as a folder.
    private static func withFolder(_ name: String, in parent: Int32 = AT_FDCWD, _ body: (Int32) -> Void) {
        let folder = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return }
        defer { close(folder) }
        body(folder)
    }

    /// The entries of the open folder `folder`, read from that descriptor (a copy of it, which
    /// `closedir` closes), sorted.
    static func names(in folder: Int32) -> [String] {
        let copy = dup(folder)
        guard let stream = fdopendir(copy) else {
            if copy >= 0 { close(copy) }
            return []
        }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != ".", name != ".." { names.append(name) }
        }
        return names.sorted()
    }

    /// Unlinks the entry `name` of the open folder `folder` when it is this user's and of
    /// `kind`. A symlink is never followed.
    static func removeOwn(_ name: String, kind: mode_t, in folder: Int32) -> Bool {
        var info = stat()
        return fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_mode & S_IFMT == kind
            && info.st_uid == getuid() && unlinkat(folder, name, 0) == 0
    }
}

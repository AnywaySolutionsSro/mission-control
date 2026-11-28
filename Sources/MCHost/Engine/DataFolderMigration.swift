import Darwin
import Foundation

/// The host folder's move from `MissionControl` to `Octopod`, when the app was renamed.
///
/// Runs once at launch, before anything opens the folder. The folder is renamed in place
/// (never copied, so the SQLite database moves with its WAL and SHM files), and the old
/// path becomes a link to the new folder: sessions that kept running across the update
/// have settings naming `…/MissionControl/hook.sock` and `…/bin/mc-hook`, and the Studio's
/// `authorized_keys` line names `…/MissionControl/bin/mc-relay` and `control.sock`, so
/// those paths must keep leading to the same files. The link is relative (`Octopod`), so it
/// still holds if the home folder moves.
///
/// Where the volume can, the move is one atomic swap (`renamex_np` with `RENAME_SWAP`): a
/// link named `Octopod` pointing at itself is made first, then swapped with the folder, so
/// the old path never stops resolving. Otherwise the folder is renamed and the link made
/// right after. Anything unexpected leaves the old folder in use and says why.
public enum DataFolderMigration {
    public static let legacyName = "MissionControl"
    public static let currentName = "Octopod"

    public enum Outcome: Equatable, Sendable {
        /// Neither folder exists: a first launch.
        case fresh
        /// Only the new folder exists.
        case current
        /// The old path is already a link (an earlier launch moved the folder).
        case alreadyMoved
        /// The folder was moved now.
        case moved
        /// Both exist as folders: the new one is used, the old one is left alone.
        case bothPresent
        /// The move failed; the app keeps using the old folder.
        case failed(String)

        /// A line for the log; nil when there is nothing worth saying.
        public var message: String? {
            let (old, new) = (DataFolderMigration.legacyName, DataFolderMigration.currentName)
            switch self {
            case .fresh, .current, .alreadyMoved:
                return nil
            case .moved:
                return "data: moved the data folder \(old) to \(new); a link at the old path keeps running sessions working"
            case .bothPresent:
                return "data: both \(old) and \(new) exist; using \(new), \(old) is left as it is"
            case .failed(let reason):
                return "data: could not move \(old) to \(new) (\(reason)); the app still uses \(old)"
            }
        }
    }

    public struct Result: Equatable, Sendable {
        /// The host folder to use.
        public let root: URL
        public let outcome: Outcome
    }

    /// The system calls the move uses, replaceable in tests. Each returns 0 or -1 with `errno`.
    public struct FileOps {
        var symlink: (String, String) -> Int32
        var swap: (String, String) -> Int32
        var rename: (String, String) -> Int32
        var unlink: (String) -> Int32

        public static var system: FileOps {
            FileOps(
                symlink: { Darwin.symlink($0, $1) },
                swap: { renamex_np($0, $1, UInt32(RENAME_SWAP)) },
                rename: { Darwin.rename($0, $1) },
                unlink: { Darwin.unlink($0) }
            )
        }

        func with(symlink: @escaping (String, String) -> Int32) -> FileOps {
            FileOps(symlink: symlink, swap: swap, rename: rename, unlink: unlink)
        }

        func with(swap: @escaping (String, String) -> Int32) -> FileOps {
            FileOps(symlink: symlink, swap: swap, rename: rename, unlink: unlink)
        }

        func with(rename: @escaping (String, String) -> Int32) -> FileOps {
            FileOps(symlink: symlink, swap: swap, rename: rename, unlink: unlink)
        }
    }

    public static func legacyFolder(in support: URL) -> URL { support.appendingPathComponent(legacyName, isDirectory: true) }
    public static func currentFolder(in support: URL) -> URL { support.appendingPathComponent(currentName, isDirectory: true) }

    /// Moves `support/MissionControl` to `support/Octopod` when only the old one exists,
    /// and says which folder the host uses.
    public static func run(support: URL, ops: FileOps = .system) -> Result {
        let old = legacyFolder(in: support)
        let new = currentFolder(in: support)
        let newKind = Kind(new.path)
        switch Kind(old.path) {
        case .symlink:
            return Result(root: new, outcome: .alreadyMoved)
        case .directory where newKind == .missing || isPlaceholder(new.path):
            return move(old: old, new: new, ops: ops)
        case .directory:
            return Result(root: new, outcome: .bothPresent)
        case .missing, .other:
            return Result(root: new, outcome: newKind == .missing ? .fresh : .current)
        }
    }

    /// The old folder when it is a link leading to `root` (the move happened): paths the
    /// host wrote before the move still name it.
    public static func legacyAlias(of root: URL) -> URL? {
        let old = legacyFolder(in: root.deletingLastPathComponent())
        guard root.lastPathComponent == currentName, Kind(old.path) == .symlink,
              old.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path
        else { return nil }
        return old
    }

    // MARK: The move

    private static func move(old: URL, new: URL, ops: FileOps) -> Result {
        if isPlaceholder(new.path) { _ = ops.unlink(new.path) }
        guard ops.symlink(currentName, new.path) == 0 else { return failed(old) }
        if ops.swap(old.path, new.path) == 0 {
            return Result(root: new, outcome: .moved)
        }
        _ = ops.unlink(new.path)
        guard ops.rename(old.path, new.path) == 0 else { return failed(old) }
        guard ops.symlink(currentName, old.path) == 0 else {
            let reason = errorText()
            _ = ops.rename(new.path, old.path)
            return Result(root: old, outcome: .failed(reason))
        }
        return Result(root: new, outcome: .moved)
    }

    private static func failed(_ old: URL) -> Result {
        Result(root: old, outcome: .failed(errorText()))
    }

    private static func errorText() -> String {
        String(cString: strerror(errno))
    }

    /// The self-pointing link `move` makes before the swap, left only if it was interrupted.
    private static func isPlaceholder(_ path: String) -> Bool {
        Kind(path) == .symlink && (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) == currentName
    }

    private enum Kind: Equatable {
        case missing, directory, symlink, other

        init(_ path: String) {
            var info = stat()
            guard lstat(path, &info) == 0 else {
                self = .missing
                return
            }
            switch info.st_mode & S_IFMT {
            case S_IFDIR: self = .directory
            case S_IFLNK: self = .symlink
            default: self = .other
            }
        }
    }
}

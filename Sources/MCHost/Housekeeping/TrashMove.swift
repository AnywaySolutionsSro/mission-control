import Darwin
import Foundation

/// Moves one item of the user's Trash back to where it was, or deletes it for good: the two
/// things a cleanup record in the Trash can be asked for (`HostEngine+CleanupRestore`).
///
/// Both work on open folders, never on a path a link could redirect:
/// - the Trash is opened without following a link, and its real path must be the Trash's
///   own path (no component of it a link);
/// - the item is looked at in the open Trash without following a link, and must be a folder
///   of the user's;
/// - a restore opens the folder it goes back into the same way, its real path equal to the
///   one the record names, and moves the item with `renameatx_np(…, RENAME_EXCL)`: the
///   system refuses the move when anything at all is at that name, so nothing is ever
///   written over, even what appears after the check;
/// - a deletion goes through `SafeRemover` with the Trash as its root.
enum TrashMove {
    enum Failure: Error, Equatable {
        /// Nothing by that name in the Trash, or no Trash.
        case gone
        /// The Trash, or the item in it, is a link, a file or someone else's.
        case notAFolder
        /// The name in the Trash is another folder now (not the device and inode logged).
        case another
        /// Something is at the path it would go back to.
        case occupied
        /// The folder it would go back into is missing or reached through a link.
        case folderGone
        case failed(errno: Int32)
    }

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    /// Moves the folder `name` out of the folder `trash` to `destination`, a plain absolute
    /// path, when it is still the folder `expected`.
    static func restore(_ name: String, expected: SafeRemover.Identity, trash: String, to destination: String) throws(Failure) {
        let trashFolder = try open(trash, ifMissing: .gone, ifLink: .notAFolder)
        defer { close(trashFolder) }
        guard try item(name, in: trashFolder) == expected else { throw .another }
        // The parent is held open: the move goes into this folder, wherever it is by then,
        // never into whatever a path names after the check (it follows the folder, not the path).
        let parent = try open((destination as NSString).deletingLastPathComponent, ifMissing: .folderGone, ifLink: .folderGone)
        defer { close(parent) }
        let leaf = (destination as NSString).lastPathComponent
        var info = stat()
        guard fstatat(parent, leaf, &info, AT_SYMLINK_NOFOLLOW) != 0 else { throw .occupied }
        guard renameatx_np(trashFolder, name, parent, leaf, UInt32(RENAME_EXCL)) == 0 else { throw moveFailure(errno: errno) }
    }

    /// What a refused move means. Both named cases come only from a change between the
    /// checks above and the move: something appeared at the name (`RENAME_EXCL`), or the
    /// item left the Trash.
    static func moveFailure(errno code: Int32) -> Failure {
        code == EEXIST ? .occupied : code == ENOENT ? .gone : .failed(errno: code)
    }

    /// Deletes the folder `name` in `trash` for good when it is still the folder `expected`,
    /// and nothing else. (`SafeRemover` checks the identity again on the folder it opened.)
    static func purge(_ name: String, expected: SafeRemover.Identity, trash: String) throws(Failure) {
        guard try identity(of: name, in: trash) == expected else { throw .another }
        do {
            try SafeRemover.removeTree(at: trash + "/" + name, expected: expected, inside: trash)
        } catch {
            throw failure(error)
        }
    }

    /// What a `SafeRemover` failure means here: a folder that changed since it was looked
    /// at is not the one the record names.
    static func failure(_ removal: SafeRemover.Failure) -> Failure {
        switch removal {
        case .changed: .another
        case .notADirectory, .outside: .notAFolder
        case .failed(let code): .failed(errno: code)
        }
    }

    /// The identity of the folder `name` in the Trash, looked at through the open Trash.
    private static func identity(of name: String, in trash: String) throws(Failure) -> SafeRemover.Identity {
        let trashFolder = try open(trash, ifMissing: .gone, ifLink: .notAFolder)
        defer { close(trashFolder) }
        return try item(name, in: trashFolder)
    }

    /// The folder at `path` opened without following a link, when its real path is `path`.
    private static func open(_ path: String, ifMissing missing: Failure, ifLink link: Failure) throws(Failure) -> Int32 {
        let folder = Darwin.open(path, directoryFlags)
        guard folder >= 0 else {
            let code = errno
            throw code == ENOENT ? missing : [ELOOP, ENOTDIR].contains(code) ? link : .failed(errno: code)
        }
        guard realPath(ofOpen: folder) == path else {
            close(folder)
            throw link
        }
        return folder
    }

    /// The identity of the folder `name` in the open folder, when it is a folder of the user's.
    private static func item(_ name: String, in folder: Int32) throws(Failure) -> SafeRemover.Identity {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            throw code == ENOENT ? .gone : .failed(errno: code)
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw .notAFolder }
        return SafeRemover.Identity(device: info.st_dev, inode: info.st_ino)
    }

    /// Where the open folder really is; empty when the system will not say.
    private static func realPath(ofOpen descriptor: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) + 1)
        _ = fcntl(descriptor, F_GETPATH, &buffer)
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}

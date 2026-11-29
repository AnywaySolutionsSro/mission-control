import Darwin
import Foundation

/// Deletes a folder for good. The one place housekeeping does that, and only for what
/// `CleanupClass.Removal.permanent` covers: what the app made and can make again, and the
/// journal of a broker that ended (its socket goes through `removeSocket`).
///
/// It removes the folder that was classified and nothing else:
/// - the path is plain (absolute, no `.`, `..` or empty component) and strictly inside the
///   real path of its root;
/// - the folder is opened without following a link, and must still be the device and inode
///   the classifier saw, at a real path equal to the path classified;
/// - everything under it is then removed relative to open descriptors (`openat`,
///   `unlinkat`), so a name swapped during the walk is never followed anywhere else;
/// - a link is unlinked, never followed; a hard-linked file loses this one name only;
/// - a folder on another device (a volume mounted inside) is not entered: the walk stops;
/// - a folder in the tree that the user owns but may not read or change (a module cache
///   written read-only) is given the owner's rights first, never through a link.
///
/// The walk stops at the first thing it cannot remove; what it removed before stays removed.
enum SafeRemover {
    struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
    }

    enum Failure: Error, Equatable {
        /// A file, not a folder.
        case notADirectory
        /// A link now, gone, another folder than the one classified, or reached through a link.
        case changed
        /// Not strictly inside its root, or not a plain absolute path.
        case outside
        case failed(errno: Int32)
    }

    /// How far the walk goes, and what tells it a folder is on another volume (replaced in tests).
    struct Walk: Sendable {
        /// Folders nested deeper than this are not entered. One descriptor stays open per
        /// level, and a process may hold 256 by default: 64 leaves the host the rest.
        var maxDepth = 64
        /// Reads an open folder (`fdopendir`).
        var list: @Sendable (Int32) -> UnsafeMutablePointer<DIR>? = { fdopendir($0) }
        /// The device a folder counts as being on, from its name and the device `fstat` gave.
        var device: @Sendable (String, dev_t) -> dev_t = { _, device in device }
    }

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    /// The device and inode of what is at `path` itself (`lstat`); nil for a link or a missing path.
    static func identity(of path: String) -> Identity? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK else { return nil }
        return Identity(device: info.st_dev, inode: info.st_ino)
    }

    /// Deletes the folder at `path` for good, only if it is still `expected` and lies inside `root`.
    static func removeTree(at path: String, expected: Identity, inside root: String, walk: Walk = Walk()) throws(Failure) {
        guard let realRoot = DiskScope.realPath(root), isPlain(path), path.hasPrefix(realRoot + "/") else { throw .outside }
        let name = (path as NSString).lastPathComponent
        // (The parent may be opened through a link: the folder's own real path is checked below.)
        let parent = open((path as NSString).deletingLastPathComponent, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { throw failure(opening: errno) }
        defer { close(parent) }
        let folder = openat(parent, name, directoryFlags)
        guard folder >= 0 else {
            // (A link opened this way is "not a directory" too: only the classified thing itself is a file.)
            let code = errno
            throw code == ENOTDIR && identity(of: path) == expected ? .notADirectory : failure(opening: code)
        }
        guard identity(ofOpen: folder) == expected, realPath(ofOpen: folder) == path else {
            close(folder)
            throw .changed
        }
        unlock(folder)
        try empty(folder, on: expected.device, depth: 0, walk)
        guard unlinkat(parent, name, AT_REMOVEDIR) == 0 else { throw .failed(errno: errno) }
    }

    /// Absolute, and every component a real name: no `.`, no `..`, no empty one.
    static func isPlain(_ path: String) -> Bool {
        path.hasPrefix("/") && path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// Why a folder could not be opened: a link, a file or nothing where it was is `changed`.
    private static func failure(opening code: Int32) -> Failure {
        [ELOOP, ENOENT, ENOTDIR].contains(code) ? .changed : .failed(errno: code)
    }

    /// (An `fstat` that fails leaves zeroes, which are no folder's identity.)
    private static func identity(ofOpen descriptor: Int32) -> Identity {
        var info = stat()
        _ = fstat(descriptor, &info)
        return Identity(device: info.st_dev, inode: info.st_ino)
    }

    /// Gives the user every right on an open folder of theirs that lacks one.
    private static func unlock(_ descriptor: Int32) {
        var info = stat()
        _ = fstat(descriptor, &info)
        if info.st_uid == getuid(), info.st_mode & S_IRWXU != S_IRWXU { _ = fchmod(descriptor, (info.st_mode & 0o7777) | S_IRWXU) }
    }

    /// Where the open folder really is, as the system resolves it; empty when it will not say.
    private static func realPath(ofOpen descriptor: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) + 1)
        _ = fcntl(descriptor, F_GETPATH, &buffer)
        return text(buffer)
    }

    /// The text of a C string held in an array, up to its first zero.
    private static func text(_ characters: [CChar]) -> String {
        String(decoding: characters.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    /// Removes everything in the open folder and closes it. Names are read first and removed
    /// after: whatever appears meanwhile stays, and the folder then cannot be removed.
    private static func empty(_ descriptor: Int32, on device: dev_t, depth: Int, _ walk: Walk) throws(Failure) {
        guard let stream = walk.list(descriptor) else {
            let code = errno
            close(descriptor)
            throw .failed(errno: code)
        }
        defer { closedir(stream) }
        var names: [[CChar]] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                Array(raw.bindMemory(to: CChar.self).prefix(Int(entry.pointee.d_namlen))) + [0]
            }
            if name != [46, 0], name != [46, 46, 0] { names.append(name) }
        }
        for name in names {
            var info = stat()
            // (A name that cannot be read is tried as a file: `unlinkat` then says why.)
            _ = fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW)
            guard info.st_mode & S_IFMT == S_IFDIR else {
                guard unlinkat(descriptor, name, 0) == 0 else { throw .failed(errno: errno) }
                continue
            }
            guard depth < walk.maxDepth else { throw .failed(errno: ENAMETOOLONG) }
            var folder = openat(descriptor, name, directoryFlags)
            // One of the user's on this volume that may not be read is opened up by its name
            // (never a link's target), only to be opened; anything else is done on the descriptor.
            if folder < 0, errno == EACCES, info.st_dev == device, info.st_uid == getuid() {
                _ = fchmodat(descriptor, name, (info.st_mode & 0o7777) | S_IRWXU, AT_SYMLINK_NOFOLLOW)
                folder = openat(descriptor, name, directoryFlags)
            }
            guard folder >= 0 else { throw .failed(errno: errno) }
            guard walk.device(text(name), identity(ofOpen: folder).device) == device else {
                close(folder)
                throw .failed(errno: EXDEV)
            }
            unlock(folder)
            try empty(folder, on: device, depth: depth + 1, walk)
            guard unlinkat(descriptor, name, AT_REMOVEDIR) == 0 else { throw .failed(errno: errno) }
        }
    }
}

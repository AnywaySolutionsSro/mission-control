import Darwin
import Foundation

/// Checks made on a path below a root *before* the kernel is asked to resolve it.
///
/// `realpath` follows every symlink, wherever it leads, and only then can the result be
/// compared with the root. A committed link such as `docs -> /net/198.51.100.1/x` makes
/// that call wait on an automounted network volume for as long as the mount takes to give
/// up. So the path is first walked here with `readlink` only, which never follows a link:
/// one that points outside the root is refused without anything outside being touched.
enum PathGuard {
    /// Links followed in one walk, as the kernel's own limit.
    static let maxLinks = 32

    /// False when some component of `relative` is a symlink that leads out of `root`: to
    /// an absolute path elsewhere, or upwards past the root. `root` is already resolved.
    /// A component that does not exist is not a link; whoever opens the path finds out.
    static func staysInside(root: String, relative: String) -> Bool {
        var walked: [String] = []
        var pending = parts(relative)
        var links = 0
        while let part = pending.popLast() {
            if part == "." { continue }
            if part == ".." {
                guard walked.popLast() != nil else { return false }
                continue
            }
            guard let target = link(at: root + "/" + (walked + [part]).joined(separator: "/")) else {
                walked.append(part)
                continue
            }
            links += 1
            guard links <= maxLinks else { return false }
            if target.hasPrefix("/") {
                // An absolute link is fine only when it names a place under the root itself.
                guard target.hasPrefix(root + "/") else { return false }
                walked = []
                pending += parts(String(target.dropFirst(root.count)))
            } else {
                pending += parts(target)
            }
        }
        return true
    }

    /// The components of `path`, last first (a stack to pop from).
    private static func parts(_ path: String) -> [String] {
        path.split(separator: "/").reversed().map(String.init)
    }

    /// The target of the symlink at `path`, or nil when it is not a symlink.
    static func link(at path: String) -> String? {
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        let length = buffer.withUnsafeMutableBytes { readlink(path, $0.baseAddress, $0.count) }
        guard length >= 0 else { return nil }
        return String(decoding: buffer.prefix(length), as: UTF8.self)
    }

    /// The mount flags of the volume holding `path` (`statfs`), or nil when it cannot be read.
    @Sendable static func mountFlags(of path: String) -> UInt32? {
        var info = statfs()
        return statfs(path, &info) == 0 ? info.f_flags : nil
    }

    /// True only for a volume this Mac holds itself: a network mount (NFS, SMB, autofs)
    /// can stall every read for minutes, so nothing is read from one.
    static func isLocal(flags: UInt32?) -> Bool {
        flags.map { $0 & UInt32(MNT_LOCAL) != 0 } ?? false
    }
}

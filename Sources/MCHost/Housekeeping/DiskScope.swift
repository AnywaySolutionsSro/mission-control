import Darwin
import Foundation
import MCProtocol

/// The folders housekeeping may look at, and the only ones it may ever remove anything
/// from: the user's home folders (hidden ones only when listed here), `~/Library/Caches`
/// and `~/Library/Developer`, the registered projects, Claude Code's scratch folder and the
/// app's own folder. A path counts by where it really is: symlinks are resolved first, so a
/// link inside an allowed folder never leads out of it.
struct DiskScope: Sendable, Equatable {
    static let homeDotFolders: Set<String> = [".cache", ".npm", ".claude", ".codex"]
    static let libraryFolders: Set<String> = ["Caches", "Developer"]

    let home: String
    let projects: [String]
    let appSupport: String
    /// `/private/tmp/claude-<uid>`: where Claude Code keeps each session's scratchpad.
    let scratchRoot: String

    init(home: String, projects: [String], appSupport: String, scratchRoot: String) {
        self.home = Self.canonical(home)
        self.projects = projects.map(Self.canonical)
        self.appSupport = Self.canonical(appSupport)
        self.scratchRoot = Self.canonical(scratchRoot)
    }

    /// The real path of `raw` (absolute, or starting with `~`) when it lies in the scope.
    func resolve(_ raw: String) -> String? {
        let path = raw == "~" || raw.hasPrefix("~/") ? home + raw.dropFirst() : raw
        // No link out of the folder it is written under is followed, so resolving cannot wait
        // on a network mount (`PathGuard`); where it really leads must be this Mac's own disk.
        guard path.hasPrefix("/"), let root = roots.first(where: { Self.isInside(path, $0) }),
              PathGuard.staysInside(root: root, relative: String(path.dropFirst(root.count))),
              let real = Self.realPath(path), PathGuard.isLocal(flags: PathGuard.mountFlags(of: real)), isAllowed(real)
        else { return nil }
        return real
    }

    /// Every folder a path may be written under, already resolved.
    private var roots: [String] {
        [scratchRoot, appSupport, home] + projects
    }

    /// Whether an already resolved path lies in the scope.
    func isAllowed(_ real: String) -> Bool {
        if ([scratchRoot, appSupport] + projects).contains(where: { Self.isInside(real, $0) }) { return true }
        guard Self.isInside(real, home) else { return false }
        let parts = real.dropFirst(home.count).split(separator: "/").map(String.init)
        guard let first = parts.first else { return true }
        if first == "Library" { return parts.count > 1 && Self.libraryFolders.contains(parts[1]) }
        return !first.hasPrefix(".") || Self.homeDotFolders.contains(first)
    }

    static func isInside(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The real path, or the path as given when nothing is there (yet).
    static func canonical(_ path: String) -> String {
        realPath(path) ?? path
    }
}

/// Measures folders without following symlinks or leaving the volume, until a deadline.
enum DiskMeter {
    static let counted: Set<Int32> = [FTS_F, FTS_D, FTS_SL, FTS_SLNONE, FTS_DEFAULT]

    /// The disk space under `path` (allocated blocks). `complete` is false when the
    /// deadline came first: the bytes are then a lower bound.
    static func size(of path: String, until deadline: Date, now: () -> Date = Date.init) -> (bytes: Int64, complete: Bool) {
        var paths: [UnsafeMutablePointer<CChar>?] = [strdup(path), nil]
        defer { free(paths[0]) }
        let stream = fts_open(&paths, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil)!
        defer { fts_close(stream) }
        var total: Int64 = 0
        var seen = 0
        while let entry = fts_read(stream) {
            if seen % 256 == 0, now() > deadline { return (total, false) }
            seen += 1
            if counted.contains(Int32(entry.pointee.fts_info)) {
                total += Int64(entry.pointee.fts_statp.pointee.st_blocks) * 512
            }
        }
        return (total, true)
    }

    /// The volume the home folder is on: its size and what is free, when the system says.
    static func volume(of path: String) -> (total: Int64, free: Int64)? {
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
        guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity, let free = values.volumeAvailableCapacityForImportantUsage
        else { return nil }
        return (Int64(total), free)
    }

    /// The modification time of `path` itself (never its target), nil when it is not there.
    static func modified(_ path: String) -> Date? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
    }

    /// `lstat`'s file type, 0 when it cannot be read.
    static func type(of path: String) -> mode_t {
        var info = stat()
        _ = lstat(path, &info)
        return info.st_mode & S_IFMT
    }
}

/// Names and sizes of what is in an allowed folder, for `disk_usage`. Never file contents.
enum DiskListing {
    static let maxEntries = 400
    static let maxRows = 30
    static let maxExpanded = 6

    /// The largest entries of `directory` (a resolved, allowed path), largest first; with
    /// `depth` 2 the largest folders are opened one level. A "+" marks a size cut short by
    /// the deadline; "@" a symlink, which is listed and not followed.
    static func lines(of directory: String, depth: Int, scope: DiskScope, deadline: Date, indent: String = "") -> [String] {
        let names = [try? FileManager.default.contentsOfDirectory(atPath: directory)].compactMap { $0 }.flatMap { $0 }
        var rows: [(label: String, bytes: Int64, complete: Bool, folder: String?)] = []
        for name in names.sorted().prefix(maxEntries) where !ProjectFiles.isSensitive(name) {
            let path = directory + "/" + name
            guard scope.isAllowed(path) else { continue }
            let type = DiskMeter.type(of: path)
            if type == S_IFLNK {
                rows.append((name + "@", 0, true, nil))
            } else {
                let measured = DiskMeter.size(of: path, until: deadline)
                rows.append((name + (type == S_IFDIR ? "/" : ""), measured.bytes, measured.complete, type == S_IFDIR ? path : nil))
            }
        }
        rows.sort { ($1.bytes, $0.label) < ($0.bytes, $1.label) }
        var lines: [String] = []
        for (index, row) in rows.prefix(maxRows).enumerated() {
            let size = HousekeepingFormat.bytes(row.bytes) + (row.complete ? "" : "+")
            lines.append(indent + size + "  " + SupervisorText.line(row.label, maxBytes: 200))
            if depth > 1, index < maxExpanded, let folder = row.folder {
                lines += Self.lines(of: folder, depth: depth - 1, scope: scope, deadline: deadline, indent: indent + "    ")
            }
        }
        return lines
    }
}

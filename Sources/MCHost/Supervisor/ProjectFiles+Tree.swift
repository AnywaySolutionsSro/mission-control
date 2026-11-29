import Darwin
import Foundation
import MCCore

/// A file or directory opened below the project root without following a link, closed when
/// it is released. An open that failed has type 0: nothing lists it and nothing reads it.
final class OpenNode {
    /// Never through a link, and never waiting on a pipe or a device.
    static let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC

    let descriptor: Int32
    /// The `fstat` type of what is open (`S_IFDIR`, `S_IFREG`, ...).
    let type: mode_t

    init(descriptor: Int32) {
        self.descriptor = descriptor
        var info = stat()
        // On failure `info` stays zeroed: type 0, which matches nothing.
        _ = fstat(descriptor, &info)
        type = info.st_mode & S_IFMT
    }

    deinit {
        close(descriptor)
    }

    /// `name` inside the open directory `parent`. `name` is one component, as `readdir` or
    /// `realpath` gave it, never a path.
    static func open(_ name: String, in parent: Int32) -> OpenNode {
        OpenNode(descriptor: openat(parent, name, flags))
    }
}

/// Walking a project: its tree, finding files by name, and the bounded search.
///
/// A walk starts at a path `resolve` accepted and goes down by descriptor: every directory
/// and file is opened relative to its open parent with `O_NOFOLLOW`, so a link put in place
/// after a check is not followed, and nothing is read through a path that could change. Only
/// regular files and directories are seen. Names that look like secrets or git's own data,
/// build folders, symlinks, pipes, sockets, devices and folders on a volume that is not
/// local are left out. Every walk has a budget of entries and a depth it does not pass.
extension ProjectFiles {
    static let maxTreeEntries = 400
    static let maxTreeDepth = 3
    static let defaultTreeDepth = 2
    static let maxTreeBytes = 16 << 10
    static let maxFound = 100
    static let maxFoundBytes = 8 << 10
    /// Directory entries one tree, one file search or one text search may read.
    static let maxFindScanned = 20_000
    static let maxNameLength = 100
    /// Folders below the starting one that a walk goes down through.
    static let maxWalkDepth = 64
    static let maxPathBytes = 1024
    static let maxShownNameBytes = 200
    static let maxShownPathBytes = 400
    static let treeStopped = "(the tree stopped: it read all the entries it may; ask for a folder inside)"
    static let foundMore = "… more (only the first \(maxFound) are listed; narrow the name or the path)"
    static let findStopped = "(the search for files stopped: it read all the entries it may; narrow the path)"

    /// What one walk may still read, and whether a bound left something out.
    struct Walk {
        var entries: Int
        var cut = false
    }

    private struct Child {
        let name: String
        let isDirectory: Bool
    }

    private struct Tree {
        var lines: [String] = []
        /// Entries past `maxTreeEntries`.
        var extra = 0
    }

    private typealias Start = (node: OpenNode, path: String)

    // MARK: - Tools

    /// The folders and files under `path`, indented two spaces a level, `depth` levels deep
    /// (1 to 3, 2 when nil). A folder at the last level shows how many entries it holds.
    /// At most 400 entries and 16 KiB; the entries left out are counted.
    func tree(_ path: String, depth: Int?, scanning limit: Int = ProjectFiles.maxFindScanned) -> Result<String, Failure> {
        let levels = min(max(depth ?? Self.defaultTreeDepth, 1), Self.maxTreeDepth)
        switch start(path) {
        case .failure(let failure):
            return .failure(failure)
        case .success(let start):
            guard start.node.type == S_IFDIR else { return .failure(.notADirectory) }
            var walk = Walk(entries: limit)
            var tree = Tree()
            render(start, level: 1, of: levels, walk: &walk, into: &tree)
            if tree.extra > 0 { tree.lines.append("… \(tree.extra) more") }
            if walk.cut { tree.lines.append(Self.treeStopped) }
            let text = tree.lines.isEmpty ? "(empty)" : tree.lines.joined(separator: "\n")
            return .success(SupervisorText.bounded(text, maxBytes: Self.maxTreeBytes))
        }
    }

    /// The files under `path` whose path from the project root holds `name` (literal text,
    /// case-insensitive), one a line. At most 100 files and 8 KiB.
    func findFiles(_ name: String, in path: String?, scanning limit: Int = ProjectFiles.maxFindScanned) -> Result<String, Failure> {
        guard !name.isEmpty, name.count <= Self.maxNameLength, !name.contains(where: \.isNewline) else {
            return .failure(.invalid("name must be one line of 1 to \(Self.maxNameLength) characters"))
        }
        switch start(path ?? ".") {
        case .failure(let failure):
            return .failure(failure)
        case .success(let start):
            var walk = Walk(entries: limit)
            var found: [String] = []
            eachFile(under: start, walk: &walk) { file, _ in
                let inside = relative(file)
                guard inside.range(of: name, options: .caseInsensitive) != nil else { return true }
                guard found.count < Self.maxFound else {
                    found.append(Self.foundMore)
                    return false
                }
                found.append(Self.shown(inside, maxBytes: Self.maxShownPathBytes))
                return true
            }
            if walk.cut { found.append(Self.findStopped) }
            let text = found.isEmpty ? "(no files found)" : found.joined(separator: "\n")
            return .success(SupervisorText.bounded(text, maxBytes: Self.maxFoundBytes))
        }
    }

    /// Lines holding `pattern` (literal text, case-insensitive) under `path`, as
    /// `file:line: text`, reading at most `maxBytes` of file content and returning at most
    /// `maxMatches` lines. `stopped` is true when a bound other than `maxMatches` ended the
    /// search or cut a file short: the byte ceiling, `maxScannedFiles`, or the walk's entries
    /// or depth. A path that cannot be used finds nothing. The pattern is the caller's to
    /// check (`invalidPattern`).
    func search(_ pattern: String, in path: String?, maxBytes: Int, maxMatches: Int)
        -> (matches: [String], bytesRead: Int, stopped: Bool)
    {
        var found = (matches: [String](), bytesRead: 0, stopped: false)
        guard case .success(let start) = start(path ?? ".") else { return found }
        var walk = Walk(entries: Self.maxFindScanned)
        var scanned = 0
        eachFile(under: start, walk: &walk) { file, open in
            guard found.matches.count < maxMatches else { return false }
            guard scanned < Self.maxScannedFiles, found.bytesRead < maxBytes else {
                found.stopped = true
                return false
            }
            scanned += 1
            let limit = min(Self.maxFileBytes, maxBytes - found.bytesRead)
            guard let data = Self.read(open(), upTo: limit) else { return true }
            found.bytesRead += data.count
            // The ceiling, not the file's own cap, cut this file short.
            if data.count == limit, limit < Self.maxFileBytes { found.stopped = true }
            let shown = Self.shown(relative(file), maxBytes: Self.maxShownPathBytes)
            Self.collect(pattern, in: data, of: shown, into: &found.matches, atMost: maxMatches)
            return true
        }
        if walk.cut { found.stopped = true }
        return found
    }

    /// Why `pattern` cannot be searched for, or nil.
    static func invalidPattern(_ pattern: String) -> Failure? {
        guard !pattern.isEmpty, pattern.count <= maxPatternLength, !pattern.contains(where: \.isNewline) else {
            return .invalid("pattern must be one line of 1 to \(maxPatternLength) characters")
        }
        return nil
    }

    /// A file name or path as one clean line of at most `maxBytes` (cut with "…"); "?" when
    /// nothing of it can be shown.
    static func shown(_ name: String, maxBytes: Int) -> String {
        let line = SupervisorText.line(name, maxBytes: maxBytes)
        return line.isEmpty ? "?" : line
    }

    // MARK: - Tree

    private func render(_ directory: Start, level: Int, of levels: Int, walk: inout Walk, into tree: inout Tree) {
        let indent = String(repeating: "  ", count: level - 1)
        for child in children(of: directory, walk: &walk) {
            let isShown = tree.lines.count < Self.maxTreeEntries
            if !isShown { tree.extra += 1 }
            let name = indent + Self.shown(child.name, maxBytes: Self.maxShownNameBytes)
            guard child.isDirectory else {
                if isShown { tree.lines.append(name) }
                continue
            }
            if level < levels {
                if isShown { tree.lines.append(name + "/") }
                render(enter(child, in: directory), level: level + 1, of: levels, walk: &walk, into: &tree)
            } else if isShown {
                let count = children(of: enter(child, in: directory), walk: &walk).count
                tree.lines.append(name + "/ (\(count)\(walk.cut ? "+" : ""))")
            }
        }
    }

    // MARK: - Walking

    /// `path`, resolved and confined by `resolve`, then opened from the root.
    private func start(_ path: String) -> Result<Start, Failure> {
        guard path.utf8.count <= Self.maxPathBytes else { return .failure(.invalid("bad path")) }
        return resolve(path).map { (openBelowRoot($0), $0) }
    }

    /// Opens a path `resolve` returned by going down from the root one component at a time,
    /// never through a link and never upwards. What cannot be opened that way has type 0.
    func openBelowRoot(_ resolved: String) -> OpenNode {
        let parts = resolved.dropFirst(root.count).split(separator: "/").map(String.init)
        guard !parts.contains(".."), !parts.contains(".") else { return OpenNode(descriptor: -1) }
        var node = OpenNode(descriptor: Darwin.open(root, OpenNode.flags | O_DIRECTORY))
        for part in parts {
            node = OpenNode.open(part, in: node.descriptor)
        }
        return node
    }

    /// A child directory, opened inside its open parent.
    private func enter(_ child: Child, in directory: Start) -> Start {
        (OpenNode.open(child.name, in: directory.node.descriptor), directory.path + "/" + child.name)
    }

    /// Calls `visit` with each regular file at or under `start`, depth first in name order,
    /// until it returns false. `visit` gets the file's absolute path and a way to open it.
    private func eachFile(under start: Start, walk: inout Walk, _ visit: (String, () -> OpenNode) -> Bool) {
        if start.node.type == S_IFREG {
            _ = visit(start.path) { start.node }
        } else {
            _ = descend(start, depth: 0, walk: &walk, visit)
        }
    }

    /// False when `visit` asked to stop.
    private func descend(_ directory: Start, depth: Int, walk: inout Walk, _ visit: (String, () -> OpenNode) -> Bool) -> Bool {
        for child in children(of: directory, walk: &walk) {
            let path = directory.path + "/" + child.name
            if !child.isDirectory {
                guard visit(path, { OpenNode.open(child.name, in: directory.node.descriptor) }) else { return false }
            } else if depth < Self.maxWalkDepth {
                guard descend(enter(child, in: directory), depth: depth + 1, walk: &walk, visit) else { return false }
            } else {
                walk.cut = true
            }
        }
        return true
    }

    /// The regular files and directories in an open directory, by name. Left out: names that
    /// look like secrets, build folders, links and every other kind of file, and a directory
    /// on a volume that is not local. What is not an open directory holds nothing.
    private func children(of directory: Start, walk: inout Walk) -> [Child] {
        var found: [Child] = []
        for name in Self.names(in: directory.node.descriptor, walk: &walk)
        where !Self.isSensitive(name) && !Self.skippedDirectories.contains(name.lowercased()) {
            var info = stat()
            // On failure `info` stays zeroed: type 0, which is left out.
            _ = fstatat(directory.node.descriptor, name, &info, AT_SYMLINK_NOFOLLOW)
            switch info.st_mode & S_IFMT {
            case S_IFREG:
                found.append(Child(name: name, isDirectory: false))
            case S_IFDIR where PathGuard.isLocal(flags: mountFlags(directory.path + "/" + name)):
                found.append(Child(name: name, isDirectory: true))
            default:
                continue
            }
        }
        return found
    }

    /// The names in an open directory, sorted. Each takes one from the walk's budget; when
    /// it runs out the walk is marked cut and the rest are not read.
    private static func names(in descriptor: Int32, walk: inout Walk) -> [String] {
        // A second descriptor for the stream, so the caller's stays usable for `openat`.
        guard let stream = fdopendir(openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)) else { return [] }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(decoding: bytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            guard name != ".", name != ".." else { continue }
            guard walk.entries > 0 else {
                walk.cut = true
                break
            }
            walk.entries -= 1
            names.append(name)
        }
        return names.sorted()
    }

    // MARK: - Files

    /// At most `limit` bytes of an open regular file; nil for anything else.
    static func read(_ node: OpenNode, upTo limit: Int) -> Data? {
        guard node.type == S_IFREG else { return nil }
        let handle = FileHandle(fileDescriptor: node.descriptor, closeOnDealloc: false)
        return (try? handle.read(upToCount: limit)) ?? Data()
    }

    /// Appends the lines of `data` that hold `pattern`, until `matches` has `limit` lines.
    /// A file with a NUL byte is binary and is not searched.
    private static func collect(_ pattern: String, in data: Data, of file: String, into matches: inout [String], atMost limit: Int) {
        guard !data.contains(0) else { return }
        let text = String(decoding: data, as: UTF8.self)
        // Most files hold no match: one pass says so before the text is split into lines.
        guard text.range(of: pattern, options: .caseInsensitive) != nil else { return }
        for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
        where line.range(of: pattern, options: .caseInsensitive) != nil {
            matches.append("\(file):\(number + 1): \(SupervisorText.line(String(line), maxBytes: maxMatchLineBytes))")
            if matches.count >= limit { return }
        }
    }
}

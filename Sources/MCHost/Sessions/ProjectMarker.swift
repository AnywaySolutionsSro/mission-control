import Darwin
import Foundation

/// What makes a folder a suggested project (P1). The marker is git's own, as the scanner
/// has always used it: a folder holding `.git`. Read without following links and without
/// trusting the file:
/// - a `.git` directory is a repository;
/// - a `.git` file (`gitdir: <path>`) naming `<repo>/worktrees/<name>` is a linked worktree
///   of another repository, never a project of its own;
/// - any other `.git` file (a submodule, `--separate-git-dir`) is a repository;
/// - a `.git` link, a `.git` that is neither file nor folder, an unreadable or oversized
///   file, or no `.git` at all is no marker.
enum ProjectMarker: Equatable, Sendable {
    case repository, linkedWorktree, unmarked

    /// A `.git` file is a line or two; anything longer is not git's.
    static let maxGitFileBytes = 4_096
    /// Child folders a container check looks at, at most.
    static let maxContainerChildren = 64
    /// Names a container check examines to find them, at most.
    static let maxContainerNames = 4_096

    /// The marker of the folder at `folder` (an absolute path).
    static func of(_ folder: String) -> ProjectMarker {
        let dotGit = folder + "/.git"
        var info = stat()
        guard lstat(dotGit, &info) == 0 else { return .unmarked }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return .repository
        case S_IFREG: break
        default: return .unmarked
        }
        guard let line = firstLine(of: dotGit), line.hasPrefix("gitdir:") else { return .unmarked }
        let target = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else { return .unmarked }
        return isWorktreeGitDir(target, from: folder) ? .linkedWorktree : .repository
    }

    /// Whether `gitDir` (as a `.git` file names it, absolute or relative to `folder`) is a
    /// linked worktree's: its parent folder is called `worktrees`.
    static func isWorktreeGitDir(_ gitDir: String, from folder: String) -> Bool {
        let absolute = gitDir.hasPrefix("/") ? gitDir : folder + "/" + gitDir
        let parent = URL(fileURLWithPath: absolute).standardizedFileURL.deletingLastPathComponent()
        return parent.lastPathComponent == "worktrees"
    }

    /// Whether `folder` holds anything called `.git`, of any type, read without following a
    /// link. A folder with a `.git` that `of` doesn't take for a marker is not git's: the
    /// scanner never takes it for a plain folder either (fails closed).
    static func hasDotGit(_ folder: String) -> Bool {
        var info = stat()
        return lstat(folder + "/.git", &info) == 0
    }

    /// A folder whose visible, real child folders are mostly linked worktrees (a folder of checkouts
    /// such as `octopod-wt`): never suggested, nor looked inside. Child folders named in
    /// `ignoring` (build and tool folders) don't count.
    static func isWorktreeContainer(_ folder: String, ignoring: Set<String> = []) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return false }
        // Folders first, then the bound: files sorted before a worktree never hide it.
        let children = names.filter { !$0.hasPrefix(".") && !ignoring.contains($0) }.sorted().prefix(maxContainerNames)
            .map { folder + "/" + $0 }.filter(isRealDirectory).prefix(maxContainerChildren)
        let worktrees = children.filter { of($0) == .linkedWorktree }.count
        return worktrees * 2 > children.count
    }

    static func isRealDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    /// The first line of the regular file at `path`, read without following a link and only
    /// when it is at most `maxGitFileBytes` of UTF-8.
    static func firstLine(of path: String) -> String? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let data = try? handle.read(upToCount: maxGitFileBytes + 1), data.count <= maxGitFileBytes,
              let text = String(data: data, encoding: .utf8)
        else { return nil }
        return text.split(whereSeparator: \.isNewline).first.map(String.init)
    }
}

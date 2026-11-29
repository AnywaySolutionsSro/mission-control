import Foundation

/// Which repository a read may open. The security boundary is that no program runs, which
/// holds whatever repository git reads; this is a scoping check on top: it closes the cheap
/// ways a project's `.git` could make the supervisor read another repository's history.
/// Whoever can write the project's `.git` while a read runs can still decide which
/// repository git reads, but never what runs.
extension HardenedSupervisorGit {
    static let maxBackPointerBytes = 4096

    /// Whether git, started in `repo`, finds the project's own repository:
    /// - the project's real parent path holds no `:` (which would split
    ///   `GIT_CEILING_DIRECTORIES`);
    /// - the git directory and the common directory are the project's own (`isOwn`);
    /// - the common directory's object and ref stores are its own (`hasOwnStore`).
    func isOwnRepository(_ repo: URL) async -> Bool {
        guard let root = ProjectFiles.realPath(repo.path), !Self.ceiling(repo).contains(":") else { return false }
        let query = ["rev-parse", "--path-format=absolute", "--absolute-git-dir", "--git-common-dir"]
        guard let output = await git(repo, query), output.status == 0 else { return false }
        let lines = String(decoding: output.stdout, as: UTF8.self).split(separator: "\n").map(String.init)
        guard lines.count == 2, let common = ProjectFiles.realPath(lines[1]),
              Self.isOwn(gitDir: lines[0], common: common, root: root)
        else { return false }
        return Self.hasOwnStore(common)
    }

    /// `objects` and `refs` are real folders, `objects/pack` a real folder or absent,
    /// `packed-refs` a regular file or absent, and there are no alternates (local or http).
    /// Symlinks deeper inside `objects` or `refs` are not checked: they could make git read
    /// another repository's objects or refs, never run anything.
    static func hasOwnStore(_ common: String) -> Bool {
        let kind = { (path: String) in ProjectFiles.kind(of: common + "/" + path) }
        return kind("objects") == S_IFDIR && kind("refs") == S_IFDIR && [S_IFDIR, 0].contains(kind("objects/pack"))
            && [S_IFREG, 0].contains(kind("packed-refs"))
            && kind("objects/info/alternates") == 0 && kind("objects/info/http-alternates") == 0
    }

    /// A main repository: both directories are `<root>/.git`. A linked worktree: `<root>/.git`
    /// is a regular file (by lstat), the git directory is `<common>/worktrees/<name>`, its
    /// `gitdir` back-pointer names `<root>/.git`, and the common directory is the real `.git` folder of the repository
    /// around it (`<main>/.git`, a directory, whose `<main>` is that repository's top level).
    static func isOwn(gitDir: String, common: String, root: String) -> Bool {
        let own = root + "/.git"
        if gitDir == own { return common == own }
        let directory = URL(fileURLWithPath: gitDir)
        let worktrees = directory.deletingLastPathComponent()
        let main = URL(fileURLWithPath: common).deletingLastPathComponent().path
        // The project's `.git` is the worktree's own `.git` file, not a symlink to another's.
        guard ProjectFiles.kind(of: own) == S_IFREG, worktrees.lastPathComponent == "worktrees", ProjectFiles.realPath(worktrees.deletingLastPathComponent().path) == common,
              URL(fileURLWithPath: common).lastPathComponent == ".git", ProjectFiles.kind(of: main + "/.git") == S_IFDIR,
              case .success(let data) = ProjectFiles.readRegularFile(
                directory.appendingPathComponent("gitdir").path, refusingOver: maxBackPointerBytes),
              let target = ProjectFiles.realPath(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines))
        else { return false }
        return target == ProjectFiles.realPath(own)
    }

    /// The folder git may not look in or above: the project's real parent.
    static func ceiling(_ repo: URL) -> String {
        let real = ProjectFiles.realPath(repo.path).map { URL(fileURLWithPath: $0) } ?? repo
        return real.deletingLastPathComponent().path
    }
}

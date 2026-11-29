import Foundation

/// `SupervisorGitReading` over a process runner.
///
/// It reads only a repository of the project's own (`isOwnRepository`): the git directory
/// git finds must be the project's `.git`, or the project's own linked-worktree directory
/// in its main repository. Anything else, including a `.git` file that points at another
/// repository and a folder that is not a repository, is refused before any read.
///
/// Every git it starts runs with the whole `GitHardening`, with discovery stopped at the
/// repository (`GIT_CEILING_DIRECTORIES` is its parent, so a folder that is not a repository
/// never reads one around it), with the repository as its work tree (`--work-tree`, whatever
/// `core.worktree` says), no mailmap file from outside it, and `diff.submodule=short`.
///
/// Before the command, each revision of `show`, `diff` and `ls-tree` is resolved with
/// `rev-parse --verify` to one full object id (`Subcommand.target`); only those ids reach
/// the command. A command that reads blobs also gets:
/// - `SupervisorGitRequest.blobGuards` (no external diff, no textconv, submodules as ids);
/// - every filter the configs name emptied (`clean`, `smudge` and `process` set to nothing,
///   `required` off), found with `git config -z --get-regexp`;
/// - the empty tree as its attribute source (`--attr-source`), so the work tree's
///   `.gitattributes` assigns no driver. `.git/info/attributes` still may, which is why the
///   drivers' programs are switched off as well.
/// A config that cannot be read refuses the request: the filters would be unknown.
struct HardenedSupervisorGit: SupervisorGitReading {
    static let emptyTreeSHA1 = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
    static let emptyTreeSHA256 = "6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321"
    static let git = URL(fileURLWithPath: "/usr/bin/git")

    let runner: any ProcessRunning

    static let notOwn = ToolRefusal("refused: the project is not a git repository of its own")
    static let maxBackPointerBytes = 4096

    func read(_ request: SupervisorGitRequest, in repo: URL) async -> Result<String, ToolRefusal> {
        guard request.arguments != nil else { return .failure(SupervisorGitRequest.invalid) }
        guard await isOwnRepository(repo) else { return .failure(Self.notOwn) }
        guard let resolved = await resolve(request, in: repo), let arguments = resolved.arguments else {
            return .failure(SupervisorGitRequest.failed)
        }
        var prefix: [String] = []
        if request.subcommand.readsBlobs {
            guard let blobs = await blobGuards(repo) else { return .failure(SupervisorGitRequest.failed) }
            prefix = blobs
        }
        guard let output = await git(repo, prefix + arguments), output.status == 0 else {
            return .failure(SupervisorGitRequest.failed)
        }
        return .success(String(decoding: output.stdout, as: UTF8.self))
    }

    /// The request with each revision its subcommand resolves replaced by its full object id;
    /// nil when one does not resolve.
    func resolve(_ request: SupervisorGitRequest, in repo: URL) async -> SupervisorGitRequest? {
        var ids: [String] = []
        for revision in request.revisions {
            guard let target = request.subcommand.target(of: revision) else { return request }
            let query = ["rev-parse", "--verify", "--quiet", "--end-of-options", target]
            guard let output = await git(repo, query), output.status == 0,
                  let id = ProjectContextGatherer.sha(
                    String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .newlines))
            else { return nil }
            ids.append(id)
        }
        return request.with(revisions: ids)
    }

    /// The filter overrides and the attribute source; nil when the config cannot be read.
    func blobGuards(_ repo: URL) async -> [String]? {
        let query = ["config", "-z", "--get-regexp", #"^(filter\..*|extensions\.objectformat)$"#]
        // `git config --get-regexp` exits 1 when nothing matches.
        guard let output = await git(repo, query), [0, 1].contains(output.status) else { return nil }
        var filters: Set<String> = []
        var tree = Self.emptyTreeSHA1
        for entry in output.stdout.split(separator: 0) {
            let text = String(decoding: entry, as: UTF8.self)
            let key = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            if key[0].lowercased() == "extensions.objectformat" {
                if key.count > 1, key[1].lowercased() == "sha256" { tree = Self.emptyTreeSHA256 }
                continue
            }
            guard let name = Self.filterName(String(key[0])) else { return nil }
            filters.insert(name)
        }
        let emptied = filters.sorted().flatMap { name in
            ["clean=", "smudge=", "process=", "required=false"].flatMap { ["-c", "filter.\(name).\($0)"] }
        }
        return emptied + ["--attr-source=" + tree]
    }

    /// The `<name>` of a `filter.<name>.<variable>` key; nil for one that could not be
    /// passed back safely as `-c filter.<name>.…=` (it would split at its `=`).
    static func filterName(_ key: String) -> String? {
        guard key.hasPrefix("filter."), let dot = key.lastIndex(of: "."), dot > key.index(key.startIndex, offsetBy: 6)
        else { return nil }
        let name = String(key[key.index(key.startIndex, offsetBy: 7)..<dot])
        guard !name.isEmpty, !name.contains("="), SupervisorGitRequest.isPlain(name) else { return nil }
        return name
    }

    /// Whether git, started in `repo`, finds the project's own repository. The parent folder
    /// may not hold a `:`, which would split `GIT_CEILING_DIRECTORIES`.
    func isOwnRepository(_ repo: URL) async -> Bool {
        guard let root = ProjectFiles.realPath(repo.path), !Self.ceiling(repo).contains(":"),
              let output = await git(repo, ["rev-parse", "--absolute-git-dir"]), output.status == 0
        else { return false }
        let gitDir = String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        return Self.isOwnGitDir(gitDir, of: root)
    }

    /// `<root>/.git`, or a linked worktree's directory (`…/.git/worktrees/<name>`) whose
    /// `gitdir` file, a small regular file, points back at `<root>/.git`.
    static func isOwnGitDir(_ gitDir: String, of root: String) -> Bool {
        let own = root + "/.git"
        if gitDir == own { return true }
        let directory = URL(fileURLWithPath: gitDir)
        let back = directory.appendingPathComponent("gitdir").path
        // `attributesOfItem` does not follow a final symlink: only a regular file is opened.
        guard directory.deletingLastPathComponent().lastPathComponent == "worktrees",
              let attributes = try? FileManager.default.attributesOfItem(atPath: back),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let handle = FileHandle(forReadingAtPath: back)
        else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBackPointerBytes) else { return false }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        guard let target = ProjectFiles.realPath(text) else { return false }
        return target == ProjectFiles.realPath(own)
    }

    /// The folder git may not look in or above: the project's parent, real path.
    static func ceiling(_ repo: URL) -> String {
        let real = ProjectFiles.realPath(repo.path).map { URL(fileURLWithPath: $0) } ?? repo
        return real.deletingLastPathComponent().path
    }

    /// `/usr/bin/env` arguments for one git in `repo`: discovery stopped at the repository,
    /// the whole `GitHardening`, and the settings every supervisor read gets.
    static func argv(_ repo: URL, _ command: [String]) -> [String] {
        let ceiling = ceiling(repo)
        let fixed = [
            "-C", repo.path, "--no-pager", "-c", "core.pager=cat", "--work-tree=" + repo.path,
            "-c", "mailmap.file=/dev/null", "-c", "mailmap.blob=", "-c", "diff.submodule=short",
        ]
        return ["GIT_CEILING_DIRECTORIES=" + ceiling] + GitHardening.arguments(git: git, fixed + command)
    }

    private func git(_ repo: URL, _ command: [String]) async -> ProcessResult? {
        try? await runner.run(GitHardening.env, Self.argv(repo, command), stdin: nil)
    }
}

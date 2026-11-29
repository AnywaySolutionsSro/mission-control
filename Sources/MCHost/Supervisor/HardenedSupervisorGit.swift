import Foundation

/// `SupervisorGitReading` over a process runner.
///
/// It reads only a repository of the project's own (`isOwnRepository`, in
/// `HardenedSupervisorGit+Ownership.swift`); anything else is refused before any read.
///
/// Every git it starts runs with the whole `GitHardening`, without the `GIT_*` variables
/// that would change which repository, objects or config it reads (`unsetVariables`), with
/// discovery stopped at the repository (`GIT_CEILING_DIRECTORIES` is its parent), with the
/// repository as its work tree (`--work-tree`, whatever `core.worktree` says), no mailmap
/// file or blob, and `diff.submodule=short`.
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
    /// The most one read returns. The runner's own output limit bounds what is held while
    /// git runs (`SystemProcessRunner.outputLimit`); either one refuses with `tooLarge`.
    static let maxOutputBytes = 4 << 20
    static let tooLarge = ToolRefusal("refused: git's answer is too large to read; ask for less")

    /// Inherited variables that would make git read another repository, other objects or
    /// another config, or run a diff program; `env -u` removes each.
    static let unsetVariables = [
        "GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_INDEX_FILE", "GIT_CONFIG", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_COUNT",
        "GIT_CONFIG_PARAMETERS", "GIT_EXTERNAL_DIFF", "GIT_NAMESPACE", "GIT_EXEC_PATH", "GIT_PAGER",
        "GIT_REPLACE_REF_BASE", "GIT_GRAFT_FILE", "GIT_SHALLOW_FILE",
    ]

    /// Set for every git: no `refs/replace` object stands in for another.
    static let setVariables = ["GIT_NO_REPLACE_OBJECTS=1"]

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
        return await answer(repo, prefix + arguments)
    }

    /// The command's output, or `tooLarge` past `maxOutputBytes` or the runner's own limit.
    func answer(_ repo: URL, _ command: [String]) async -> Result<String, ToolRefusal> {
        let output: ProcessResult
        do {
            output = try await runner.run(GitHardening.env, Self.argv(repo, command), stdin: nil)
        } catch ProcessRunnerError.outputTooLarge {
            return .failure(Self.tooLarge)
        } catch {
            return .failure(SupervisorGitRequest.failed)
        }
        guard output.status == 0 else { return .failure(SupervisorGitRequest.failed) }
        guard output.stdout.count <= Self.maxOutputBytes else { return .failure(Self.tooLarge) }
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

    /// `/usr/bin/env` arguments for one git in `repo`: discovery stopped at the repository,
    /// the whole `GitHardening`, and the settings every supervisor read gets.
    static func argv(_ repo: URL, _ command: [String]) -> [String] {
        let ceiling = ceiling(repo)
        let fixed = [
            "-C", repo.path, "--no-pager", "-c", "core.pager=cat", "--work-tree=" + repo.path,
            "-c", "mailmap.file=/dev/null", "-c", "mailmap.blob=", "-c", "diff.submodule=short",
        ]
        let unset = unsetVariables.flatMap { ["-u", $0] }
        return unset + setVariables + ["GIT_CEILING_DIRECTORIES=" + ceiling] + GitHardening.arguments(git: git, fixed + command)
    }

    func git(_ repo: URL, _ command: [String]) async -> ProcessResult? {
        try? await runner.run(GitHardening.env, Self.argv(repo, command), stdin: nil)
    }
}

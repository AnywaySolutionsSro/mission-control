import Foundation

/// `SupervisorGitReading` over a process runner.
///
/// Every command runs with the whole `GitHardening` and with the repository as its work
/// tree (`--work-tree`, whatever `core.worktree` says) and no mailmap file from outside it.
/// A command that reads blobs also gets:
/// - every filter the repository's or the user's config names emptied (`clean`, `smudge`
///   and `process` set to nothing, `required` off), found with a hardened `git config`;
/// - the empty tree as its attribute source (`--attr-source`), so the work tree's
///   `.gitattributes` assigns no driver; `.git/info/attributes` still may, which is why the
///   drivers' programs are switched off as well (`--no-ext-diff --no-textconv`).
/// A config that cannot be read refuses the request: the filters would be unknown.
struct HardenedSupervisorGit: SupervisorGitReading {
    static let emptyTreeSHA1 = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
    static let emptyTreeSHA256 = "6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321"

    let runner: any ProcessRunning

    func read(_ request: SupervisorGitRequest, in repo: URL) async -> Result<String, ToolRefusal> {
        guard let arguments = request.arguments else { return .failure(SupervisorGitRequest.invalid) }
        var prefix = ["--work-tree=" + repo.path, "-c", "mailmap.file=/dev/null", "-c", "mailmap.blob="]
        if request.subcommand.readsBlobs {
            guard let blobs = await blobGuards(repo) else { return .failure(SupervisorGitRequest.failed) }
            prefix += blobs
        }
        guard let output = await git(repo, prefix + arguments), output.status == 0 else {
            return .failure(SupervisorGitRequest.failed)
        }
        return .success(String(decoding: output.stdout, as: UTF8.self))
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

    private func git(_ repo: URL, _ command: [String]) async -> ProcessResult? {
        try? await runner.run(GitHardening.env, ProjectContextGatherer.gitArguments(repo: repo, command), stdin: nil)
    }
}

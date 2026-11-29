import Foundation

/// `SupervisorGitReading` over the host's one hardened git (`HardenedGit`).
///
/// It reads only a repository of the project's own (`isOwnRepository`, in
/// `HardenedSupervisorGit+Ownership.swift`); anything else is refused before any read.
///
/// Every git it starts goes through `HardenedGit.run` as a read of history alone: in the
/// sandbox, with the whole `GitHardening` (no `GIT_*` variable of the host's environment, no
/// replace ref, no mailmap file or blob, `diff.submodule=short`, every filter the configs
/// name emptied), with the repository as its pinned work tree whatever `core.worktree`
/// says, with discovery stopped at the repository (`GIT_CEILING_DIRECTORIES` is its
/// parent), and with the empty tree as its attribute source (`--attr-source`), so the work
/// tree's `.gitattributes` assigns no driver.
///
/// Before the command, each revision of `show`, `diff`, `merge-base` and `ls-tree` is
/// resolved with `rev-parse --verify` to one full object id (`Subcommand.target`); only
/// those ids reach the command. A command that reads blobs also gets
/// `SupervisorGitRequest.blobGuards` (no external diff, no textconv, submodules as ids).
/// A config that cannot be read refuses the request: the filters would be unknown.
struct HardenedSupervisorGit: SupervisorGitReading {
    static let emptyTreeSHA1 = GitHardening.emptyTreeSHA1
    static let emptyTreeSHA256 = GitHardening.emptyTreeSHA256

    let runner: any ProcessRunning
    /// The host's git (`GitTools`), which `runner` runs.
    let tools: GitTools

    static let notOwn = ToolRefusal("refused: the project is not a git repository of its own")
    /// The most one read returns. The runner's own output limit bounds what is held while
    /// git runs (`SystemProcessRunner.outputLimit`); either one refuses with `tooLarge`.
    static let maxOutputBytes = 4 << 20
    static let tooLarge = ToolRefusal("refused: git's answer is too large to read; ask for less")

    func read(_ request: SupervisorGitRequest, in repo: URL) async -> Result<String, ToolRefusal> {
        guard request.arguments != nil else { return .failure(SupervisorGitRequest.invalid) }
        guard await isOwnRepository(repo) else { return .failure(Self.notOwn) }
        guard let resolved = await resolve(request, in: repo), let arguments = resolved.arguments else {
            return .failure(SupervisorGitRequest.failed)
        }
        return await answer(repo, arguments)
    }

    /// The command's output, or `tooLarge` past `maxOutputBytes` or the runner's own limit.
    func answer(_ repo: URL, _ command: [String]) async -> Result<String, ToolRefusal> {
        let output: ProcessResult
        do {
            output = try await run(repo, command)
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

    /// One git in `repo`, as a read of history alone that looks no higher than the repository.
    func run(_ repo: URL, _ command: [String]) async throws -> ProcessResult {
        try await HardenedGit(runner: runner, tools: tools)
            .run(command, in: repo.path, history: GitHardening.History(ceiling: Self.ceiling(repo)))
    }

    func git(_ repo: URL, _ command: [String]) async -> ProcessResult? {
        try? await run(repo, command)
    }
}

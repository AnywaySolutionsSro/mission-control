/// Every git and gh argument vector the host uses, in one place. Values in them are
/// checked before they get here: branches by `BranchName.isSafe`, paths are absolute
/// paths the host chose, commits are full hashes.
enum GitCommands {
    static let logLimit = 10
    static let fieldSeparator: Character = "\u{1F}"
    static let recordSeparator: Character = "\u{1E}"

    static let status = ["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=normal"]
    static let log = ["log", "-n", String(logLimit), "--no-color", "--format=%h%x1f%s%x1f%an%x1f%ct%x1e"]
    static let head = ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"]
    /// Every index entry with its tag, NUL-separated: lower-case for assume-unchanged, `S`
    /// for skip-worktree.
    static let indexFlags = ["ls-files", "-v", "-z"]

    static func worktreeAdd(branch: String, path: String, base: String) -> [String] {
        ["worktree", "add", "-b", branch, path, base]
    }

    /// Without `--force`: git refuses while the worktree has changes.
    static func worktreeRemove(path: String) -> [String] {
        ["worktree", "remove", path]
    }

    /// `-d`, never `-D`: git refuses while the branch has unmerged commits.
    static func deleteMergedBranch(_ branch: String) -> [String] {
        ["branch", "-d", branch]
    }

    /// Commits on `branch` that HEAD (of the checkout it runs in) does not have.
    static func unmergedCount(branch: String) -> [String] {
        ["rev-list", "--count", "HEAD..refs/heads/" + branch]
    }

    /// The push as the confirmation shows it: exactly the previewed commit, to the branch of
    /// the same name at the previewed address, never `--force` or `+` (`commit` is a full
    /// hash and `BranchName.isSafe` keeps every other form out). A commit made after the
    /// preview is not what this pushes. What really runs is `HardenedGit.push`.
    static func shownPush(destination: String, branch: String, commit: String) -> [String] {
        ["push", destination, commit + ":refs/heads/" + branch]
    }

    /// After a push to `origin`'s address: what `origin` now has, as a push by name would
    /// have noted it. `--no-deref`: the ref itself is written, never one it points at (a
    /// repository can make `refs/remotes/origin/<branch>` a symbolic ref to any branch).
    static func trackPushed(branch: String, commit: String) -> [String] {
        ["update-ref", "--no-deref", "refs/remotes/origin/" + branch, commit]
    }

    /// After a push: the branch follows what was just pushed (a push of a commit sets none).
    static func setUpstream(branch: String) -> [String] {
        ["branch", "--set-upstream-to=origin/" + branch, branch]
    }

    /// Every address `git push origin` would send to, with the repository's URL rewrites
    /// applied, one a line.
    static let pushURL = ["remote", "get-url", "--push", "--all", "origin"]
    /// The branch `origin` calls its default (`origin/main`); fails when it never said.
    static let defaultBranch = ["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"]

    static let ghAuthStatus = ["auth", "status", "--hostname", "github.com"]
    static let ghPullRequestFields = "number,title,state,url,isDraft,reviewDecision,mergeable,statusCheckRollup"

    static func ghPullRequest(branch: String) -> [String] {
        ["pr", "view", branch, "--json", ghPullRequestFields]
    }

    /// The repository `gh` would open a pull request in (for a fork, its upstream).
    static let ghRepository = ["repo", "view", "--json", "nameWithOwner,visibility"]

    /// In the previewed repository and no other, from the previewed branch as `origin`
    /// already has it: with `--head` gh never pushes anything itself.
    static func ghCreateDraft(repository: String, branch: String) -> [String] {
        ["pr", "create", "--fill", "--draft", "--repo", repository, "--head", branch]
    }
}

/// Branch names the host makes, and which ones it will push.
enum BranchName {
    static let prefix = "mc/"
    /// Never pushed, whatever `origin` calls its default: work reaches these through a
    /// pull request.
    static let protected: Set<String> = ["main", "master"]
    static let maxSlugLength = 32
    static let idLength = 8
    static let maxLength = 200
    static let fallbackSlug = "session"
    private static let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/-".unicodeScalars)

    /// `mc/<first 8 id characters>-<slug of the title>`, all `[a-z0-9-]` after the prefix.
    static func make(sessionId: String, title: String) -> String {
        let id = String(sessionId.lowercased().unicodeScalars.filter(isSlugScalar).map(Character.init).prefix(idLength))
        var slug = String(slugify(title).prefix(maxSlugLength))
        while slug.hasSuffix("-") { slug.removeLast() }
        if slug.isEmpty { slug = fallbackSlug }
        return prefix + (id.isEmpty ? slug : id + "-" + slug)
    }

    /// A conservative subset of git's ref-name rules that also keeps every option and
    /// force form out: `[A-Za-z0-9._/-]` only, no leading `-` `.` `/`, no trailing `/` `.`
    /// or `.lock`, no `..` `//` `/.`, not `HEAD`. (`+` and `:` are not allowed at all.)
    static func isSafe(_ name: String) -> Bool {
        guard (1...maxLength).contains(name.utf8.count),
              name.unicodeScalars.allSatisfy(allowed.contains),
              let first = name.first, !"-./".contains(first),
              let last = name.last, !"/.".contains(last),
              !name.contains(".."), !name.contains("//"), !name.contains("/."),
              !name.hasSuffix(".lock"), !name.contains(".lock/"),
              name != "HEAD"
        else { return false }
        return true
    }

    private static func isSlugScalar(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar)
    }

    private static func slugify(_ text: String) -> String {
        var result = ""
        for scalar in text.lowercased().unicodeScalars {
            if isSlugScalar(scalar) {
                result.unicodeScalars.append(scalar)
            } else if !result.isEmpty, !result.hasSuffix("-") {
                result.append("-")
            }
        }
        return result
    }
}

/// A full commit hash as `rev-parse` prints it.
enum CommitHash {
    static func isValid(_ text: String) -> Bool {
        (text.utf8.count == 40 || text.utf8.count == 64)
            && text.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }
}

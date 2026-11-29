# Git, worktrees and review

The host runs `git` and `gh` itself for three features: session worktrees, the Git panel and the review. Agents run their own git commands inside their sessions. Those go through the rules engine, not through this code.

| Feature | Host code | Protocol types |
|---|---|---|
| Git panel and worktrees | `Sources/MCHost/Git/`, `Sources/MCHost/Engine/HostEngine+Git.swift` | `Sources/MCProtocol/Git.swift` |
| Review | `Sources/MCHost/Review/` | `Sources/MCProtocol/Review.swift` |

A project that is not a git repository (`ProjectInfo.hasGit == false`) runs sessions but gets none of these features.

## How the host runs git

`GitRunner` (`Sources/MCHost/Git/GitTools.swift`) runs every command as an argument array:

```
/usr/bin/env -C <dir> <fixed environment> <git or gh> <args>
```

- `GitTools.locate()` finds `git` and `gh` once at start. `gh` is optional.
- `GitCommands` (`Sources/MCHost/Git/GitCommands.swift`) holds every argument vector in one place.
- Reads time out after 15 s (`GitService.readTimeout`). Writes time out after 120 s. Output is capped at 1 MiB.

### Hardening

A repository's config can name programs that git starts on ordinary commands. A session that edits freely could plant one. `GitHardening` (`Sources/MCHost/Git/GitHardening.swift`) puts these options on every git command line, where they win over the repository's and the user's config:

| Option | Effect |
|---|---|
| `core.fsmonitor=false` | No fsmonitor program |
| `core.hooksPath=/dev/null` | No hook runs |
| `core.sshCommand=ssh` | The system's ssh |
| `log.showSignature=false`, `push.gpgSign=false`, `gpg.program`, `gpg.ssh.program`, `gpg.x509.program` set to `/usr/bin/false` | No signature program |
| `protocol.ext.allow=never` | No `ext::` remote |

The environment adds `GIT_TERMINAL_PROMPT=0`, `GIT_OPTIONAL_LOCKS=0`, `GIT_NO_LAZY_FETCH=1` and `LC_ALL=C`. `--no-pager` is always passed.

### Untrusted output

A branch name, a commit subject or a pull request title can hold anything.

- `GitOutputParser` parses `git status --porcelain=v2 --branch -z` and the log. It sanitises and bounds display text and drops fields with the wrong shape.
- `GitHubParser` parses `gh pr view --json`. Links must start with `https://github.com/`. At most 50 checks are kept.
- `GitHubURL` (`Sources/MCProtocol/Git.swift`) is the only kind of web address the app opens from git or GitHub output.

## Targets

A client names a `GitTarget`: `session(id:)` or `project(path:)`. The host resolves it and never takes a directory from the client (`HostEngine+Git.swift`).

- A session target is a session the host knows, or one whose worktree it kept.
- A project target must match a scanned project exactly.

## The Git panel

`ClientMessage.gitStatus(target:)` is answered with `gitInfo(GitInfo)`: the branch, the sync state, the changes, the last 10 commits (`GitCommands.logLimit`), the branch's pull request and the project's kept worktrees.

- The pull request comes from the host's own `gh` login. The token never leaves the host. `GitHubAccess` says whether `gh` is `available`, `notInstalled`, `signedOut` or `failed`.

## Writing actions

`GitAction` has three cases: `push`, `createDraftPR` and `removeWorktree`. Each takes two steps (`Sources/MCHost/Git/GitService+Actions.swift`).

1. **Preview.** `previewGitAction(target:action:)` is answered with `gitActionPreview`. It says exactly what will run, in which directory and where it publishes. It carries a single-use token.
2. **Confirm.** `confirmGitAction(token:)` runs exactly what was previewed, once. The answer is `gitActionResult`.

`GitConfirmations` (`Sources/MCHost/Git/GitConfirmations.swift`) keeps the tokens.

- A token lives 120 s (`GitConfirmations.lifetime`).
- A token is spent on the first attempt, valid or not.
- At most 32 are outstanding.

A push or pull request is bound to the branch, the commit HEAD was at, and the destination. At confirmation these are read again. A commit added since the preview refuses with "New commits were made since the preview". A changed remote refuses with "The destination changed since the preview".

What the commands are:

| Action | Command |
|---|---|
| `push` | `git push origin <commit>:refs/heads/<branch>`, then `git branch --set-upstream-to=origin/<branch> <branch>` |
| `createDraftPR` | `gh pr create --fill --draft --repo <owner/name>` |
| `removeWorktree` | `git worktree remove <path>`, then `git branch -d <branch>` |

Nothing here forces, merges, deletes unmerged work or publishes a default branch.

- `BranchName.protected` holds `main` and `master`. Whatever `origin` names as its default branch is refused too.
- `BranchName.isSafe` checks every branch name before it reaches a command line.
- `PushDestination` accepts an https, ssh or local push address, and shows it without credentials.

## Session worktrees

A session started with `SessionIsolation.worktree` works in its own git worktree (`Sources/MCHost/Git/GitService+Worktrees.swift`).

### Creation

- `HostEngine.checkout(for:isolation:title:)` asks `GitService` for the worktree when the session starts.
- The command is `git worktree add -b <branch> <path> <base>`. The base is the project's HEAD.
- The branch is `mc/<first 8 id characters>-<slug>` (`BranchName.make`). The slug comes from the session's title, prompt or project name, cut to 32 characters.
- The path is `<host folder>/worktrees/<16 hex of SHA-256(repo path)>/<session id>`. Worktrees sit outside every repository, so they never show in a repository's `git status`.
- `HostEngine.checkoutRoot(of:)` returns the worktree as the session's project root. The rules engine judges edits against it.

`WorktreeRegistry` (`Sources/MCHost/Git/WorktreeRegistry.swift`) remembers each worktree in `worktrees/registry.json`. The file is mode 0600 and written atomically. Both directory levels are mode 0700. At most 1 000 records are kept. Records that do not check out on load are dropped.

### When a session ends

`GitService.sessionEnded` settles the worktree.

- If it holds no uncommitted files and its branch has no commits the project's HEAD lacks, it is removed.
- Otherwise it is kept. It shows as a `KeptWorktree` on the project's Git panel until the user removes it with `removeWorktree`.
- Removal never uses `--force`. `git worktree remove` refuses if anything changed. `git branch -d` refuses unless the branch is merged.
- If the pending work cannot be read, nothing is removed.

`HostEngine.sweepWorktrees` runs at start and every 10 minutes (`HostEngine.worktreeSweepInterval`). It settles worktrees whose sessions are gone. It is skipped when the store cannot say which sessions live. A live session's worktree is never touched.

If a session fails to start, `GitService.discardWorktree` removes its fresh worktree and branch.

## Review

The review shows what a session changed. Answers go to the requesting client only (`Sources/MCHost/Review/HostEngine+Review.swift`).

| Request | Answer | Content |
|---|---|---|
| `listChanges(sessionId:base:)` | `changes(ChangeList)` | The changed files |
| `fileDiff(sessionId:path:base:)` | `fileDiff(FileDiff)` | One file's hunks |
| `readFile(sessionId:path:startLine:)` | `fileChunk(FileChunk)` | Lines of a text file |

### Bases

`ReviewBase` says what the changes are compared with:

- `head`: the working tree and index against HEAD.
- `sessionStart`: against the commit that was HEAD when the session started. `ReviewStartStore` keeps that commit in one small file per session under `review/` in the host folder, so it survives a restart.
- `upstream`: against the merge base with the branch's upstream.

A base from a newer peer reads as `head`.

### Computing changes

`ChangeReview` (`Sources/MCHost/Review/ChangeReview.swift`) runs git in the session's directory: the project, or its worktree.

- The options are `diff --no-color --no-ext-diff --no-textconv --find-renames --relative --submodule=short --src-prefix=a/ --dst-prefix=b/`, and every call gets `-c diff.submodule=short`. A changed submodule is two "Subproject commit" lines, never the diff of the files in it, whatever the repository's `diff.submodule` says. The prefixes are fixed, whatever `diff.mnemonicPrefix` or `diff.noprefix` say.
- Pathspecs are literal. Paths are relative to the session's directory and limited to it.
- `GitChangeParser` parses `git diff --raw --numstat -z` and `git diff -U3`. Names arrive NUL-separated and are never unquoted. Hunk bodies are consumed by the counts in their headers, so a content line that looks like a header cannot start a new hunk.
- **One file's patch is of that file only.** `fileDiff` asks git for the listed file's path (and its old path for a rename) as pathspecs. A pathspec that names a folder matches every file under it. So when a file became a folder (`conf` is now `conf/.env`), or was renamed into a folder of its own name (`conf` to `conf/app.txt`), git's output also holds the files under that folder, sensitive ones included. `GitChangeParser.patch(_:of:)` therefore cuts the output into sections at the lines that start with `diff --`. A section is the file's own only when that line equals, byte for byte, a `diff --git a/<name> b/<name>` header for the file's own names (`headers(for:)`, with names quoted the way git quotes them under `core.quotePath=true`). Only those sections are parsed. Every other section is dropped unread, and so is content that has no header at all. When something was dropped, the answer carries `FileDiff.note`: "Changes to other files under this path are not shown." (`ChangeReview.otherFilesNote`). The other files stay available one by one, each under its own checks. Lines git prints before a file's own header are not another file's and raise no note. Only the file's own sections are measured against `ReviewLimits.maxDiffBytes` (`GitChangeParser.sections(_:of:)`), so a large file beside it does not make the diff "too large". When the own sections have no hunks, are not binary and hold an `old mode` line, the note says "The file's mode changed; its content did not." (`ChangeReview.modeChangedNote`); with other files left out, both sentences are in the note. The Review panel draws the note as one line above the diff (`ReviewDiffPane.notice`, `Sources/MCUI/Views/Review/ReviewDiffPane.swift`); the supervisor's `session_diff` prints it first. Both share this code.

### Reading files

`ReviewFileReader` (`Sources/MCHost/Review/ReviewFileReader.swift`) serves the file viewer.

- The path is relative and has no `..`.
- `PathGuard` (`Sources/MCHost/Process/PathGuard.swift`) walks the path with `readlink` only. A symlink that leads out of the directory is refused before anything outside is touched.
- `ReadScope.reviewPlace` then checks that the file lies inside the directory by path and by file identity.
- `SensitiveNames` refuses files that commonly hold secrets, also when a symlink leads to one.
- The file is opened without following a final symlink. The opened descriptor's own path is checked again.
- Only regular UTF-8 files without NUL bytes are served.

No file is read on the engine's actor. Reads run on `BlockingReads` (`Sources/MCHost/Process/BlockingReads.swift`) with a 5 s deadline, so a read that hangs on a dead network volume cannot keep the host from answering an approval.

### Limits

`ReviewLimits` (`Sources/MCProtocol/Review.swift`) is shared by host and client.

| Limit | Value |
|---|---|
| `maxFiles` | 500 |
| `maxDiffBytes` | 512 KiB |
| `maxFileBytes` | 1 MiB |
| `chunkLines` | 4 000 |
| `chunkBytes` | 32 KiB (one line on the link; see [remote-link.md](remote-link.md#chunk-sizes)) |
| `maxLineCharacters` | 2 000 |
| `maxPathBytes` | 1 024 |
| `maxAnswerBytes` | 900 KiB, so every answer fits the 1 MiB line cap |

`ReviewText` makes diff and file lines safe to draw. Tabs become spaces. Every other hidden scalar becomes a visible token.

## Client side

- `GitPanelModel` (`Sources/MCUI/Model/Git/GitPanelModel.swift`) and `Sources/MCUI/Views/Git/` show the panel and the confirmation sheet.
- `ReviewModel` and `FileViewerModel` (`Sources/MCUI/Model/Review/`, with `ReviewRows.swift`) and `Sources/MCUI/Views/Review/` show the review.

The manual describes both from the user's side: [../manual/README.md](../manual/README.md).

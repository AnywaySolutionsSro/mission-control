# Git, worktrees and review

The host runs `git` and `gh` itself for three features: session worktrees, the Git panel and the review. Agents run their own git commands inside their sessions. Those go through the rules engine, not through this code.

| Feature | Host code | Protocol types |
|---|---|---|
| Git panel and worktrees | `Sources/MCHost/Git/`, `Sources/MCHost/Engine/HostEngine+Git.swift` | `Sources/MCProtocol/Git.swift` |
| Review | `Sources/MCHost/Review/` | `Sources/MCProtocol/Review.swift` |

A project that is not a git repository (`ProjectInfo.hasGit == false`) runs sessions but gets none of these features.

## How the host runs git

`HardenedGit` (`Sources/MCHost/Git/HardenedGit.swift`) is the only code that starts git. Every caller holds one, directly or through `GitRunner` (`Sources/MCHost/Git/GitTools.swift`):

| Caller | What it runs |
|---|---|
| `GitService` (through `GitRunner`) | The Git panel, worktrees, push |
| `LeftoverScanner`, `LeftoverCleaner` (through `GitRunner`) | Housekeeping's worktree and build-folder checks |
| `ChangeReview` | The review's listing and diffs |
| `ArtifactLister` | Changed files for the artifact list |
| `ProjectContextGatherer` | Branch, HEAD and recent commits for the supervisor |

`HardenedGitTests.onlyHardenedGitStartsGit` reads every file under `Sources/` and fails when another file names a git executable, builds git's argument vector or hands git to a process runner.

Each call is three processes, all argument arrays started through `/usr/bin/env`:

1. `git rev-parse --absolute-git-dir` finds the repository from the directory.
2. `git config --list --show-scope --null --includes` lists what every config file names.
3. The command itself:

```
/usr/bin/env -C <dir> -u <git variables>… <fixed environment> <settings> <git> <overrides> --git-dir=<found> --work-tree=<found> <subcommand> <added options> <args>
```

- `GitTools.locate()` finds `git` and `gh` once at start. `gh` is optional. `ChangeReview`, `ArtifactLister` and `ProjectContextGatherer` use `GitTools.systemGit` (`/usr/bin/git`).
- `GitCommands` (`Sources/MCHost/Git/GitCommands.swift`) holds the argument vectors of the panel and the worktrees.
- Reads time out after 15 s (`GitService.readTimeout`). Writes time out after 120 s. Output is capped at 1 MiB.
- A step that fails stops the call: git's own failure comes back and the command does not run. A directory that is not in a checkout (a bare repository too) reads as "not a git checkout".

### Hardening

A repository's config and attributes can name programs that git starts on ordinary commands, and can point git outside the repository. An agent can write `.git/config`, `.gitattributes` and `.git/info/attributes` in its workspace. A sandboxed agent that plants one would escape its sandbox the next time the host ran git there. `GitHardening` (`Sources/MCHost/Git/GitHardening.swift`) and `HardenedGit` close each way in:

| Way in | What closes it |
|---|---|
| Hooks (`core.hooksPath`, `.git/hooks`) | `-c core.hooksPath=/dev/null` |
| `core.fsmonitor`, `core.pager`, `pager.<cmd>`, `core.editor`, `sequence.editor`, `core.askPass`, `core.gitProxy`, `core.alternateRefsCommand` | Each overridden with `-c` (to `false`, `cat`, `/usr/bin/false` or empty), and `--no-pager` |
| `core.sshCommand` | `-c core.sshCommand=false`; the system's `ssh` for a push |
| Signature programs (`gpg.program`, `gpg.ssh.program`, `gpg.x509.program`, `gpg.ssh.defaultKeyCommand`, `log.showSignature`) | Set to `/usr/bin/false` or empty; nothing is signed or verified |
| `diff.external`, `diff.<driver>.command`, `diff.<driver>.textconv` | `-c diff.external=`, and `--no-ext-diff --no-textconv` on every `diff`, `log` and `show` |
| `filter.<name>.clean`, `.smudge`, `.process` | Every filter name the config listing shows (any file, any scope, includes followed) is set empty with `required=false` |
| `credential.helper`, `credential.<url>.helper` | The list is emptied. A push gets back the helpers of the user's own and the system's config, never the repository's |
| Aliases | Only the subcommands in `GitHardening.subcommands` run; anything else is refused before git starts |
| `core.worktree` | `--git-dir` and `--work-tree` are pinned. The work tree is the folder the host finds itself (`HardenedGit.checkout`): the parent of a `.git` directory, or the nearest folder with a `.git` file for a linked worktree or submodule |
| `git diff` between two files outside a repository (`--no-index`, also implied by two outside paths) | `--no-index` is refused. A `diff` takes only full object ids before `--`, paths after `--` are relative with no `..`, and a `--` is always there |
| A revision that expands to nothing (`<root>^@`), which turns a diff of two commits into one of the work tree | The same rule: a `diff` takes only full object ids, so names are resolved first with `rev-parse --verify … ^{commit}` |
| `rev-parse <name>` telling whether a file exists | A `rev-parse` of a name without `--verify` is refused |
| `--output=<file>`, `--ext-diff`, `--textconv`, `--exec`, `--upload-pack`, `--receive-pack` and their abbreviations | Refused (`GitHardening.refusedOptions`). A push carries the one `--receive-pack` the host chose |
| Submodules: `diff.submodule=diff` or `log`, and the `git status` git runs inside each submodule, both under the submodule's own config | `--submodule=short --ignore-submodules=all` on every `diff`, `log` and `show`, `--ignore-submodules=all` on `status`, and `-c diff.submodule=short -c submodule.recurse=false -c status.submoduleSummary=false` |
| `status.showUntrackedFiles=no`, which makes a worktree with new files look clean to `git status` and to `git worktree remove` | `-c status.showUntrackedFiles=all` |
| `core.trustctime=false` or `core.checkStat=minimal`, with which an edit of the same size whose mtime was put back shows in no status and is deleted by `git worktree remove` | `-c core.trustctime=true -c core.checkStat=default` |
| Files marked assume-unchanged or skip-worktree, whose edits no status shows and `git worktree remove` deletes | Before any worktree is removed, `GitRunner.hidesNothing` lists the index (`git ls-files -v -z`) and refuses when an entry carries a lower-case tag or `S` |
| `remote.<name>.receivepack`, and the hooks of a push destination on this Mac | `--receive-pack` is always given. For a local destination it is a git with `core.hooksPath=/dev/null` |
| `ext::` remotes | `-c protocol.ext.allow=never`; `PushDestination` refuses them too |
| Git variables in the host's own environment (`GIT_DIR`, `GIT_EXTERNAL_DIFF`, …) | Removed with `env -u` (`GitHardening.unset`) |

The settings that depend on the repository (filters and credential helpers) go through `GIT_CONFIG_COUNT`, `GIT_CONFIG_KEY_<n>` and `GIT_CONFIG_VALUE_<n>`, where any filter name is safe to pass. Command-line and environment settings win over every config file, and a repository's `include.path` or `includeIf` only adds more files below them.

The environment also sets `GIT_TERMINAL_PROMPT=0`, `GIT_OPTIONAL_LOCKS=0`, `GIT_NO_LAZY_FETCH=1` and `LC_ALL=C`. Pathspecs are literal (`--literal-pathspecs`), except for `check-ignore`, which takes plain names.

A config the host cannot answer in full runs nothing: a listing it cannot parse, a filter whose name is not UTF-8, or more than 512 filters (`HardenedGit.maxFilters`) throws `GitToolError.unsafeConfiguration`.

`gh` starts git itself. `GitRunner.gh` runs it through `HardenedGit.tool`, which puts the same overrides, pins (`GIT_DIR`, `GIT_WORK_TREE`) and emptied filters in gh's environment. gh chooses its gits' arguments, so `--no-ext-diff` and `--no-textconv` are not added for it; `diff.external` is still overridden.

#### What is not closed

- **A filter written between the listing and the command.** The host reads the filter names just before the command. A program that rewrites `.git/config` and the attributes in a loop can name a new filter in that gap, and git will run it. Git has no setting that turns every filter off. See [security.md](security.md#known-gaps).
- **A push destination swapped after the check.** The destination is read again right before the push, but git resolves `origin` once more itself.

Both need a process that is already running as an agent in that repository at that moment.

`GitVectorTests` plants each way in with a program that writes a marker file, runs every git operation the host performs against the real git, and checks that the marker was never written and the answers are still right.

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
| `push` | `git push --receive-pack=<the host's> origin <commit>:refs/heads/<branch>`, then `git branch --set-upstream-to=origin/<branch> <branch>`. The preview shows it without `--receive-pack` |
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
- Removal never uses `--force`. `GitService.removeIfClean` first refuses a worktree whose index hides files from git (`GitRunner.hidesNothing`), on every path: a session ending, the sweep and **Remove worktree…**. `git worktree remove` refuses if anything changed. `git branch -d` refuses unless the branch is merged.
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

- The options are `diff --no-color --find-renames --relative`, plus what `HardenedGit` adds to every diff (see [Hardening](#hardening)).
- Every base is resolved to a full commit id first, with `rev-parse --verify`.
- Pathspecs are literal. Paths are relative to the session's directory and limited to it.
- `GitChangeParser` parses `git diff --raw --numstat -z` and `git diff -U3`. Names arrive NUL-separated and are never unquoted. Hunk bodies are consumed by the counts in their headers, so a content line that looks like a header cannot start a new hunk.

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
| `chunkBytes` | 384 KiB |
| `maxLineCharacters` | 2 000 |
| `maxPathBytes` | 1 024 |
| `maxAnswerBytes` | 900 KiB, so every answer fits the 1 MiB line cap |

`ReviewText` makes diff and file lines safe to draw. Tabs become spaces. Every other hidden scalar becomes a visible token.

## Client side

- `GitPanelModel` (`Sources/MCUI/Model/Git/GitPanelModel.swift`) and `Sources/MCUI/Views/Git/` show the panel and the confirmation sheet.
- `ReviewModel` and `FileViewerModel` (`Sources/MCUI/Model/Review/`, with `ReviewRows.swift`) and `Sources/MCUI/Views/Review/` show the review.

The manual describes both from the user's side: [../manual/README.md](../manual/README.md).

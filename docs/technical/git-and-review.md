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
| `HardenedSupervisorGit` | The supervisor tools' reads of commits, trees and refs (see [supervisor.md](supervisor.md)) |

`HardenedGitTests.onlyHardenedGitStartsGit` reads every file under `Sources/` and fails when another file names a git executable, builds git's argument vector, names `sandbox-exec` or hands git to a process runner.

It has four entry points:

- `run`: everything that stays on this Mac. Sandboxed.
- `invocation`: the same call, prepared but not started, for a caller that reads git's output as a stream. `GitRunner.hidesNothing` hands it to `HiddenChangeScan` (`Sources/MCHost/Housekeeping/HiddenChangeScan.swift`), which starts it and reads `git ls-files -v -z` chunk by chunk.
- `push`: the one command that reaches another machine. It does not run in the repository.
- `tool`: GitHub's `gh`, which starts git itself. Sandboxed.

### The git itself

- `GitTools` (`Sources/MCHost/Git/GitTools.swift`) is the host's git: the `git` and `gh` paths and the `GitInstalls` that learns what that git is made of. Nothing about it is process-wide. The composition root (`Sources/Octopod/OctopodApp.swift`) calls `GitTools.locate(lookup:isExecutable:)` once, with a real process runner as the lookup and `GitTools.isExecutableFile` as the check (`locate` has no default for it: a test passes its own), and `HostRuntime` hands that value to the engine (`HostEngine(gitTools:)`: its git service, change review and artifact lister) and to the supervisor (`SupervisorService(git:)`: the project context, scheduled ideas and its git read tools). `gh` is optional. `GitTools.none` has neither and runs nothing. None of these parameters has a default; `HostRuntimeGitWiringTests` checks that every part receives the one value. `LiveDefaultsTests` allows `locate(lookup:` only in the composition root and `GitInstalls(runner:` only in `GitTools.swift`.
- `GitInstalls` (`Sources/MCHost/Git/GitInstall.swift`) looks at the git once, through its own runner: the real binary (`xcrun -f git` for `/usr/bin/git`, which only finds and starts the developer tools' git), its version (`git --version`) and its `git-core` folder (`git --exec-path`). These questions run without the host's own `GIT_` variables.
- **The host starts the real binary** (`GitInstall.binary`), never `/usr/bin/git`. That one has to find its git first, which it cannot always do inside the sandbox, and it is not among the programs the sandbox allows.
- A git older than the May 2024 security releases is refused (`GitInstall.Version.isSafe`, `GitToolError.gitTooOld`): it would ignore `GIT_NO_LAZY_FETCH`. The floors are 2.39.4, 2.40.2, 2.41.1, 2.42.2, 2.43.4, 2.44.1 and 2.45.1.
- `GitCommands` (`Sources/MCHost/Git/GitCommands.swift`) holds the argument vectors of the panel and the worktrees.
- Reads time out after 15 s (`GitService.readTimeout`). Writes time out after 120 s. Output is capped at 1 MiB. The listing of a whole index for the worktree check is not held at all: it is streamed (`HiddenChangeScan`, at most 256 MiB and 60 s).
- Each call is three short processes. `SystemProcessRunner` lets go of a process and its pipes as soon as it has ended; a queued deadline no longer keeps them open until the timeout passes. Each run waits for its process on a thread of its own, which ends with the run, and its deadline and SIGKILL grace fire on the runner's own serial queue, `deadlines` (`Sources/MCHost/Process/SystemProcessRunner.swift`). So many long-running children never hold up a later run: Dispatch's shared pool (`DispatchQueue.global()`) is not used. Two more threads read stdout and stderr as output arrives. When a grandchild keeps a pipe open, the run waits 2 s for the pipes, returns what it read, and the readers stop within 100 ms (`readerPoll`); the pipes are not closed under them. A read or a wait that a signal interrupts (`EINTR`) is tried again; any other error ends that reader. A run costs three threads while it runs, and the runner sets no limit on how many run at once: that bound is its callers'.

### A local git: `run`

Each call is three processes. All are argument arrays, and all run in the sandbox:

1. `git rev-parse --absolute-git-dir` finds the repository from the directory.
2. `git config --list --show-scope --null --includes` lists what every config file names.
3. The command itself:

```
/usr/bin/sandbox-exec -p <profile> /usr/bin/env -C <dir> -u <git variables>… <fixed environment> <settings> <git> <overrides> --git-dir=<found> --work-tree=<found> <subcommand> <added options> <args>
```

A step that fails stops the call: git's own failure comes back and the command does not run. A directory that is not in a checkout (a bare repository too) reads as "not a git checkout".

### Hardening

A repository's config and attributes can name programs that git starts on ordinary commands, and can point git outside the repository. An agent can write `.git/config`, `.gitattributes` and `.git/info/attributes` in its workspace. A sandboxed agent that plants one would escape its sandbox the next time the host ran git there.

**The boundary is the sandbox.** `GitInstall.profile` is a Seatbelt profile that allows everything except starting a program, and then allows exactly `/usr/bin/env`, the real git binary (as named and as the file system resolves it) and the files under `git-core`:

```
(version 1)(allow default)(deny lsopen)(deny process-exec*)(allow process-exec* (literal "/usr/bin/env") (literal "<real git>") (subpath "<git-core>"))
```

`(deny lsopen)` closes the other way to start a program: asking LaunchServices to open an app, a file or an address. It is in every profile: git's, gh's and the local push's.

A hook, filter, pager, external diff, textconv, fsmonitor, credential helper or any other program is refused by the kernel ("Operation not permitted"), whatever the config says and whenever it was written. Git's own children (`git worktree add` starts several) still run.

**The overrides are a courtesy**, so that git does not fail on what the sandbox would refuse, and so that its output is what the parsers expect. `GitHardening` (`Sources/MCHost/Git/GitHardening.swift`) holds them:

| Setting or option | What the host does |
|---|---|
| Hooks (`core.hooksPath`, `.git/hooks`) | `-c core.hooksPath=/dev/null` |
| `core.fsmonitor`, `core.pager`, `pager.<cmd>`, `core.editor`, `sequence.editor`, `core.askPass`, `core.gitProxy` | Each overridden with `-c`, and `--no-pager` |
| `core.sshCommand` | `-c core.sshCommand=false`; the system's `ssh` for a push |
| Signature programs (`gpg.program`, `gpg.ssh.program`, `gpg.x509.program`, `gpg.ssh.defaultKeyCommand`, `log.showSignature`) | Set to `/usr/bin/false` or empty; nothing is signed or verified |
| `diff.external`, `diff.<driver>.command`, `diff.<driver>.textconv` | `-c diff.external=`, and `--no-ext-diff --no-textconv` on every `diff`, `diff-tree`, `log` and `show` |
| `filter.<name>.clean`, `.smudge`, `.process` | Every filter name the config listing shows (any file, any scope, includes followed) is set empty with `required=false`. A filter written after the listing is not emptied: git then reports that it could not run it |
| Aliases | Only the subcommands in `GitHardening.subcommands` run; anything else is refused before git starts |
| Submodules | `--submodule=short --ignore-submodules=dirty` on every `diff`, `diff-tree`, `log` and `show`, `--ignore-submodules=dirty` on `status`, and `-c diff.submodule=short -c diff.ignoreSubmodules=dirty -c submodule.recurse=false -c status.submoduleSummary=false`. No git starts inside a submodule. A submodule at another commit still shows; what changed inside it does not |
| `ext::` remotes | `-c protocol.ext.allow=never`; `PushDestination` refuses them too |

These are not about programs. They keep git reading the right thing:

| Way in | What closes it |
|---|---|
| `core.worktree` | `--git-dir` and `--work-tree` are pinned. The work tree is the folder the host finds itself (`HardenedGit.checkout`): the parent of a `.git` directory, or the nearest folder with a `.git` file for a linked worktree or submodule |
| `git diff` between two files outside a repository (`--no-index`, also implied by two outside paths) | `--no-index` is refused. A `diff` takes only full object ids before `--`, paths after `--` are relative with no `..`, and a `--` is always there |
| A revision that expands to nothing (`<root>^@`), which turns a diff of two commits into one of the work tree | The same rule: names are resolved first with `rev-parse --verify … ^{commit}` |
| `rev-parse <name>` telling whether a file exists | A `rev-parse` of a name without `--verify` is refused |
| `--output=<file>`, `--ext-diff`, `--textconv`, `--exec`, `--upload-pack`, `--receive-pack` and their abbreviations | Refused (`GitHardening.refusedOptions`) |
| Replace refs, which show another object under the id that was asked for | `GIT_NO_REPLACE_OBJECTS=1` |
| A partial clone fetching a missing object through `remote.<name>.uploadpack` | `GIT_NO_LAZY_FETCH=1`, the version floor, and the sandbox |
| `status.showUntrackedFiles=no`, `core.untrackedCache` | `-c status.showUntrackedFiles=all -c core.untrackedCache=false` |
| `core.trustctime=false` or `core.checkStat=minimal`, with which an edit of the same size whose mtime was put back shows in no status and is deleted by `git worktree remove` | `-c core.trustctime=true -c core.checkStat=default` |
| Files marked assume-unchanged or skip-worktree, whose edits no status shows and `git worktree remove` deletes | Before any worktree is removed, `GitRunner.hidesNothing` lists the index (`git ls-files -v -z`) and refuses when an entry carries a lower-case tag or `S` |
| `i18n.logOutputEncoding`, which would re-encode what a commit says | `-c i18n.logOutputEncoding=UTF-8` |
| Settings that reshape a diff (`diff.mnemonicPrefix`, `diff.srcPrefix`, `diff.dstPrefix`, `diff.noprefix`, `diff.context`, `diff.interHunkContext`, `diff.renames`, `diff.algorithm`, `color.diff`, `column.ui`, `core.attributesFile`) | Each overridden with `-c` |
| `mailmap.file`, `mailmap.blob` | `-c mailmap.file=/dev/null -c mailmap.blob=` |
| Git variables in the host's own environment | `env -u` removes every name in `GitHardening.unset` and every other `GIT_` variable the host inherited, except `GIT_ASKPASS` |

The settings that depend on the repository (the emptied filters) go through `GIT_CONFIG_COUNT`, `GIT_CONFIG_KEY_<n>` and `GIT_CONFIG_VALUE_<n>`, where any filter name is safe to pass. Command-line and environment settings win over every config file, and a repository's `include.path` or `includeIf` only adds more files below them.

The environment also sets `GIT_TERMINAL_PROMPT=0`, `GIT_OPTIONAL_LOCKS=0` and `LC_ALL=C`. Pathspecs are literal (`--literal-pathspecs`), except for `check-ignore`, which takes plain names.

A config the host cannot answer in full runs nothing: a listing it cannot parse, a filter whose name is not UTF-8, or more than 512 filters (`HardenedGit.maxFilters`) throws `GitToolError.unsafeConfiguration`.

A read of history alone (`run(…, history:)`, used by `HardenedSupervisorGit`) also sets `GIT_CEILING_DIRECTORIES` to the repository's parent and `--attr-source` to the empty tree.

### A push: `push`

A push needs ssh or a credential helper, which are programs, so it cannot run in the sandbox above. Instead the repository's config never takes part in it:

1. `git rev-parse --path-format=absolute --git-path objects` (sandboxed, in the repository) names its object folder.
2. `git init --bare --template= --object-format=<sha1 | sha256> <host folder>/git-push/push-<uuid>.git` (sandboxed) makes an empty git directory of the host's own, in the repository's object format. It is removed after the push.
3. The push runs from that directory:

```
/usr/bin/env -C <host dir> … GIT_ALTERNATE_OBJECT_DIRECTORIES=<objects> GIT_ALLOW_PROTOCOL=<file | https:ssh> <git> <overrides> --git-dir=<host dir> push --receive-pack=<the host's> <previewed address> <commit>:refs/heads/<branch>
```

- The destination is the literal address the preview showed. No `pushurl`, `insteadOf`, `remote.<name>.receivepack`, `http.*`, push option, followed tag or `push.negotiate` of the repository applies. The user's own and the system's config still do, with their credential helpers.
- `GIT_ALLOW_PROTOCOL` allows only the transport of that address.
- A remote with more than one push address is refused at the preview and again at the confirmation ("origin has more than one push address"): `GitCommands.pushURL` reads `remote get-url --push --all origin`.
- After a successful push the host notes it in the repository (`git update-ref --no-deref refs/remotes/origin/<branch> <commit>`) and sets the upstream, both through `run`. `--no-deref` writes that ref itself: a repository can make it a symbolic ref to any branch, which a plain update would move.
- git refuses the upstream when origin is not set up to fetch the branch (a single-branch clone). The push stands, and the result says "Its upstream could not be set: origin is not set up to fetch this branch."
- **A destination on this Mac** is a repository the agent may have written, and its receiving side is a git this host runs. That push is sandboxed too. The sandbox also allows the shell git starts the receiving side through, and `/usr/bin/true`, and it denies writing any file but those under the destination and the host's push folder (`(deny file-write*)`, then those two and `/dev/null`). The receiving side is `'<real git>' -c core.hooksPath=/dev/null -c core.fsmonitor=false -c core.alternateRefsCommand=true -c receive.denyCurrentBranch=refuse -c receive.denyDeleteCurrent=refuse -c receive.autogc=false -c gc.auto=0 -c maintenance.auto=false receive-pack`: none of its hooks runs, and a checked-out branch is never updated.

### `gh`: `tool`

`gh` starts git itself. `GitRunner.gh` runs it through `HardenedGit.tool`:

- **In git's sandbox.** The profile also allows gh itself (as named and as resolved) and `GitTools.ghPrograms` (`/usr/bin/security`, where its sign-in is kept). Every process gh starts inherits that sandbox, so a git it starts can run no filter, hook or diff program, whatever arguments gh gives it and whenever the config was written. There is no wrapper around gh's git: the inherited sandbox already holds it, and a wrapper would need a shell among the allowed programs.
- **With the hardening in its environment**: the overrides, the pins (`GIT_DIR`, `GIT_WORK_TREE`) and the emptied filters, so its gits do not fail on what the sandbox refuses.
- **With the host's git first on `PATH`** (the folder of the real binary).
- **With no credential helper of the repository**: the list is emptied, then the helpers of every scope but `local`, `worktree` and `command` come back. Apple's bundled keychain helper has the scope `unknown` and stays.

`gh pr create` is always given `--head <branch>`, so gh never pushes.

The supervisor's `pull_request` tool reads through `GitService.info`, so it takes this same path.

### What is not closed

- **A remote push is not sandboxed.** It runs the user's own ssh and credential helpers, from a directory that holds nothing of the repository's.
- **A change made in the same second as git's last look.** Git compares a file's change time in whole seconds. An edit made in the same second as the last index refresh, with its mtime put back, is invisible to git whatever the config says.
- **A work tree named through a `.git` file.** An agent can point its workspace's `.git` at another repository. The host then reads that repository, sandboxed. `HardenedSupervisorGit` refuses such a project; the Git panel and review do not.
- **A program gh's sandbox allows.** gh may start itself and `/usr/bin/security`. Nothing a repository says can name another program, but those two run as the user.
- **If the sandbox cannot be applied** (the host itself started inside a sandbox that forbids it), every local git fails with `sandbox-exec`'s own error, which the panel shows. The host does not fall back to an unsandboxed git.

`GitVectorTests` and `GitBoundaryTests` plant each way in with a program that writes a marker file, show it live with plain git, run the host's git against the real git, and check that the marker was never written and the answers are still right.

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
| `push` | `git push <previewed address> <commit>:refs/heads/<branch>`, run from a git directory of the host's own (see [A push](#a-push-push)), then `git update-ref refs/remotes/origin/<branch> <commit>` and `git branch --set-upstream-to=origin/<branch> <branch>` |
| `createDraftPR` | `gh pr create --fill --draft --repo <owner/name> --head <branch>` |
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
- Removal never uses `--force`. `GitService.removeIfClean` first refuses a worktree whose index hides files from git (`GitRunner.hidesNothing`), on every path: a session ending, the sweep and **Remove worktree…**. It then moves the worktree's exports to the project (`SessionExport.rescue`, `Sources/MCHost/Engine/SessionExport+Rescue.swift`): each plain file in `<worktree>/.octopod/exports` is copied to a new file (`O_EXCL`; a taken name gets `-2` … `-20`) in `<repo>/.octopod/exports`, made as an export makes it, and only then unlinked. A link, a folder, an unreadable folder or a failed copy or unlink refuses the removal with `GitService.exportsRefusal`, and the worktree is kept. Housekeeping's `LeftoverCleaner` does the same before its `git worktree remove`. `git worktree remove` refuses if anything changed. `git branch -d` refuses unless the branch is merged.
- If the pending work cannot be read, nothing is removed.
- Confirming a removal re-resolves the session's place (`HostEngine.gitPlace`) and `GitService.removeKept` refuses with "The worktree is in use again or already gone." unless the session is still ended, the record belongs to the previewed project, and `git worktree remove <path>` for the record's path is exactly the previewed command.
- The client sends a removal's `previewGitAction` even for a session it knows is gone (`AppModel.scope(of:)` leaves `.removeWorktree` out): a kept worktree's session has always ended. Other per-session Git requests of a gone session are not sent.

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

- The options are `diff --no-color --find-renames --relative --submodule=short --src-prefix=a/ --dst-prefix=b/`, plus what `HardenedGit` adds to every diff (see [Hardening](#hardening)).
- Every base is resolved to a full commit id first, with `rev-parse --verify`.
- A changed submodule is two "Subproject commit" lines, never the diff of the files in it, whatever the repository's `diff.submodule` says. The prefixes are fixed, whatever `diff.mnemonicPrefix` or `diff.noprefix` say.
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

No file is read on the engine's actor. Reads run on `BlockingReads` (`Sources/MCHost/Process/BlockingReads.swift`) with a 5 s deadline, which fires on a queue of its own (`octopod.blocking-reads.deadlines`), never Dispatch's shared pool, so a read that hangs on a dead network volume cannot keep the host from answering an approval.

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

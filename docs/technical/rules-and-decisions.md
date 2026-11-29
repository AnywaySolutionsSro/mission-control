# Rules engine and decisions

An agent asks before it uses a tool. The host answers from deterministic rules where it can. Everything else becomes a pending decision that waits for the user.

- The rules live in `Sources/MCCore/`. They have no I/O beyond `stat` and reading a gitfile.
- The decision flow lives in `Sources/MCHost/Engine/HostEngine+Hooks.swift`, `HostEngine+Messages.swift` and `HostEngine+Questions.swift`.

How a permission request reaches the host belongs to the session engine. Today that is the hook relay. See [session-engine-tmux.md](session-engine-tmux.md).

## The fail-safe rule

Nothing allows on an error.

- `RuleEngine` returns `.escalate` or `.undecided` for anything it cannot model.
- `HostEngine.permission` returns no decision when anything throws. The agent then shows its own prompt.
- Only two things ever produce an allow: a rule's `.allow`, or an explicit decision by the user.

## RuleEngine

`RuleEngine.evaluate(toolName:toolInput:projectRoot:cwd:)` (`Sources/MCCore/RuleEngine.swift`) returns a `RuleOutcome`:

| Outcome | Meaning |
|---|---|
| `.allow(rule:)` | Safe to run without asking. The rule's name is recorded |
| `.escalate(reason:)` | A hard rule. Only the user may allow it |
| `.undecided` | No rule applies. The user decides |

### By tool

| Tool | Rule |
|---|---|
| `TodoWrite` | Allowed (`read-only-tool`) |
| `Read`, `Glob`, `Grep`, `LS` | `ReadScope.place` decides: allowed inside scope, escalated for a sensitive path, undecided outside |
| `Edit`, `Write`, `MultiEdit` | `evaluateEdit` on `file_path` |
| `NotebookEdit` | `evaluateEdit` on `notebook_path` |
| `Bash` | `evaluateBash` on `command` |
| Anything else | Undecided |

### Edits

`evaluateEdit` resolves the project root and the target with `PathResolver` (symlinks followed, `..` applied to the resolved parent).

- The path cannot be resolved: escalate, `invalid edit path`.
- The target is not inside the root: escalate, `edit outside project`. "Inside" needs both the path bytes and the file identity (`FileID`: device and inode) to agree.
- The target is a control file: escalate, `edit to control file`.
- Otherwise: allow, `edit-in-project`.

`ControlFiles` lists what configures tools that run code or grant permissions:

- anything under `.git`, `.claude`, `.husky`, `.vscode`, `.idea`, or `.github/workflows`;
- files named `.mcp.json`, `.envrc`, `.npmrc`, `.yarnrc`, `.yarnrc.yml`, `.gitattributes`, `.gitmodules`, `.git`, `.tool-versions`, `.nvmrc`;
- the files that make a directory a bare git repository: `HEAD`, `commondir`, `gitdir`, `packed-refs`, `FETCH_HEAD`, `ORIG_HEAD`.

Names are compared after case folding.

### Reads

`ReadScope` (`Sources/MCCore/ReadScope.swift`) says where a read may happen without asking.

- **Allowed:** inside the project, checked by path and by file identity, or under a read-only toolchain root.
  - System roots: `/usr`, `/bin`, `/System`, `/Library/Developer`, `/opt/homebrew`. `/System/Volumes` is excluded, because it links back into the data volume.
  - Home roots: `Library/Developer`, `.swiftpm`, `.cargo/registry`, `.npm`, `.cache`.
- **Sensitive:** always escalates with `read of sensitive path`. Under the home folder: `.ssh`, `.aws`, `.gnupg`, `Library/Keychains`, and the host's own folder (under both its names).
- **Outside:** anything that cannot be pinned down. An unresolvable path, a relative path without a cwd, `~`, a glob or `..` in a pattern.

### Bash

`evaluateBash` runs these steps. Any failure escalates.

1. A command longer than `RuleEngine.maxCommandLength` (16 384 scalars) escalates with `command too long`.
2. `ShellSplitter.parse` (`Sources/MCCore/ShellSplitter.swift`) splits the line into simple commands. It splits on `;`, `&&`, `||`, `|`, `|&`, `&` and newlines. It returns `nil`, and the command escalates as `unparseable shell`, for anything it cannot model: `$(`, backticks, `<(`, `>(`, here-docs, here-strings, `eval`, subshells, unbalanced quotes, a trailing backslash, NUL, a misplaced operator.
3. `CommandNormalizer.normalize` (`Sources/MCCore/CommandRules.swift`) reduces each simple command to a `NormalizedCommand`. It removes wrappers (`env`, `command`, `builtin`, `exec`, `nohup`, `noglob`, `nocorrect`), variable assignments and git global options. It expands `sh -c` scripts for `bash`, `sh`, `zsh`, `dash`, `ksh`, at most `CommandNormalizer.maxDepth` (4) deep. The executable becomes its lower-cased basename. It refuses with `non-ASCII command name`, `unknown git option` or `shell reads stdin`.
4. Each command is checked against the escalate list. The first hit escalates with the pattern's name.
5. A read-only command that names a sensitive path escalates.
6. Every command must match an allow pattern, and everything it reads must be in scope. If one does not, the whole line is undecided. Otherwise the line is allowed under the first command's rule name.

Escalation also looks behind the head of a command:

- `sudo`, `su` and `doas` match wherever they appear as a word (`matchesAnywhere`).
- When a command is not allowed, every argument that names an escalate command or a shell starts a new check from there, so `xargs git push` is caught. More than `RuleEngine.maxScanStarts` (64) such starts escalates without scanning.

Read-only git commands are allowed only when the cwd resolves to exactly the project root and `.git` there is a real directory, or a gitfile whose repository is an existing directory outside the project (`RuleEngine.isRepositoryRoot`). Git reads repository config, so a repository planted inside the project must not be trusted.

## The policy

`Policy.default` (`Sources/MCCore/Policy.swift`) holds the two lists. A `CommandPattern` has a `name`, an `argv` prefix and an `ArgumentRule` for what follows.

- Allow patterns match `argv` as an exact prefix.
- Escalate patterns match case-insensitively and may skip option tokens between their words, so `npm --access=public publish` matches `npm publish`.
- `ArgumentRule` is one of `any`, `none`, `forbidding`, `requiring`, `closed`. A `closed` rule (`ClosedArguments`) names every flag, every option with a value, and what operands may look like. An option value may never start with `-`.

### Allowed commands

| Group | Commands |
|---|---|
| Reading | `ls`, `cat`, `head`, `tail`, `wc`, `pwd`, `echo`, `which` |
| Searching | `grep` and `rg` with closed option sets; `find` without `-delete`, `-exec`, `-execdir`, `-ok`, `-okdir`, `-fls`, `-fprint`, `-fprint0`, `-fprintf` |
| Git, read-only | `git status`, `git diff` and `git show` (both need `--no-ext-diff`), `git log`, `git branch` alone, `git branch --list`, `git rev-parse` |
| Swift | `swift build`, `swift test` with closed options |
| JavaScript | `npm`/`pnpm`/`yarn` `test`; `npm run`/`pnpm run`/`yarn run` `test`, `build`, `lint`, `typecheck`; `npx vitest`, `npx vitest run`, `npx jest`, `npx tsc --noEmit` |
| Python | `pytest` with closed options |
| Go | `go test`, `go build`, `go vet` with closed options |
| Rust | `cargo test`, `cargo build`, `cargo check` with closed options |
| Others | `php artisan test`, `composer test`, `make test`, each with no arguments |

### Escalated commands

| Group | Commands |
|---|---|
| Git | `git push`, `git reset --hard`, `git clean`, `git branch -d/-D/--delete`, `git rebase`, `git merge` |
| GitHub | `gh pr create`, `gh pr merge`, `gh release`, `gh repo delete` |
| Deleting | `rm` with `-r`, `-R`, `--recursive`, `-f` or `--force` |
| Privilege | `sudo`, `su`, `doas`, anywhere in the command |
| Remote | `ssh`, `scp`, `rsync` |
| Uploads | `curl` with `-X`/`--request` of post, put, delete or patch, or `-d`, `-F`, `-T`, `--data*`, `--form*`, `--json*`, `--upload-file*` |
| Publishing | `npm`/`pnpm`/`yarn` `publish`; `vercel`, `fly`, `flyctl`, `kubectl`; `terraform apply`, `terraform destroy` |
| Databases | `php artisan migrate*`, `artisan migrate*`, `prisma migrate deploy`, `rails db:*`, `rake db:*`, `dropdb`, `psql -c` with drop, delete or truncate |
| Mail | `mail`, `sendmail` |

A change to either list changes what runs without asking. Treat it as security-sensitive. `Tests/MCCoreTests/RuleEngineTests.swift` and `EvasionTests.swift` cover the lists and the ways around them.

## Related scopes in MCCore

The same file-identity rules guard other features:

- `ArtifactScope` (`Sources/MCCore/ArtifactScope.swift`): which project files may be served as artifacts.
- `ReadScope+Review.swift`: the review's file reads.
- `SensitiveNames` (`Sources/MCCore/SensitiveNames.swift`): one list of file and folder names that commonly hold secrets. Artifacts, the review, the supervisor's file tools and attachments all use it. Template names (`.env.example`, `.env.sample`, `.env.template`) are let through.

## Permission modes

`PermissionMode` is chosen per session. It is passed to the agent at launch and also read by the host.

| Mode | Claude Code (`ClaudeCommand`) | Codex (`CodexCommand`) |
|---|---|---|
| `rules` | `--permission-mode default` | `--ask-for-approval on-request` |
| `acceptEdits` | `--permission-mode acceptEdits` | `--ask-for-approval on-request` |
| `bypass` | `--permission-mode bypassPermissions` | `--ask-for-approval never` |

- Codex always runs with `--sandbox workspace-write`. No mode leaves the sandbox.
- A Codex session in `bypass` still asks about MCP tools its config does not pre-approve. The host allows those under the rule name `bypass-mode` (`HostEngine.bypassAllows`).
- A Claude session in `bypass` still asks about its protected folders. Those requests go through the rules and reach the user.

## The decision flow

`HostEngine.permission` handles one permission request.

1. **Re-attach.** If a decision with this `requestId` exists, the request re-attaches to it. The session and the tool name must match. A resolved decision is answered at once. A pending one waits again.
2. **Question.** If the tool is `AskUserQuestion`, the request becomes a question. See below.
3. **Evaluate.** `rules.evaluate` runs with the session's checkout root and the `cwd` from the payload.
4. **Record.** A `DecisionRecord` is built. `Headline.make` writes the one-line headline (at most 120 characters). `Headline.detail` writes the detail, cut to 16 384 bytes (`Headline.maxDetailBytes`). For Bash it is the command. What changes how the command runs is in `Headline.Detail.notes`, apart from the text (see [session-engine-structured.md](session-engine-structured.md#approval-broker)); the hook engine does not put notes on its records. A Bash call that asks to run outside the sandbox (`Headline.disablesSandbox`) is escalated before the rules are asked, with the reason "asks to run outside the sandbox". A cut detail sets `detailTruncated`.
5. **Allowed by rule.** The record is stored as `allowed` with `decidedBy: .rule(name)`. `decisionResolved` is emitted. The agent gets an allow.
6. **Needs the user.** The record is stored as `pending` with `ruleReason`: the escalate reason, or `not covered by rules` (`HostEngine.undecidedReason`). `decisionCreated` is emitted, the session becomes `waitingOnMe`, and the phone is told. The request then waits.

If clients cannot be told (`announce` throws), the record is expired with `host could not announce the decision`. Nobody may decide what no client saw.

### Waiting and the grace period

`DecisionWaiters` (`Sources/MCHost/Engine/DecisionWaiters.swift`) holds the requests waiting on each decision.

- A waiter is a continuation that resumes with the reply.
- When the last waiter of a decision goes away, a grace timer starts. `HostEngine.defaultGracePeriod` is 10 s.
- A request that re-attaches in time cancels the timer.
- When the timer fires, the decision expires with `answered in terminal or session ended`, and `decisionResolved` is emitted.

At host start, every decision left pending by an earlier run gets a grace period.

### Deciding

`ClientMessage.decide` reaches `HostEngine.decideChecked`, then `decide`.

- `Store.resolve` applies the verdict. The first decision wins.
- Deciding an already resolved decision returns its current record to that client only and creates no event.
- The user's message is cleaned with `TextSanitizer.plain` and cut to 500 characters (`HostEngine.maxMessageLength`).
- Every waiter is resumed with the reply. `decisionResolved` is emitted. The session's status is settled.
- A deny carries the message back to the agent.

From a laptop, approving a request the rules escalated needs a presence proof. A request that is merely `not covered by rules` does not. See [presence-and-phone.md](presence-and-phone.md).

### Expiry

A pending decision expires, never silently allows:

- its grace period ran out;
- its session ended or was retired (`HostEngine.expirePending`);
- the host could not announce it.

## Questions

Claude's `AskUserQuestion` is a question, not a permission (`Sources/MCHost/Engine/HostEngine+Questions.swift`, `Sources/MCProtocol/Questions.swift`).

- The request becomes a pending decision that carries a parsed `QuestionPrompt`, whatever the rules or the permission mode say.
- `QuestionLimits` bounds it: at most 4 questions with 4 options each.
- `ClientMessage.answerQuestion` with answers stores them (`Store.answer`) and replies with an allow whose `updatedInput` is Claude's own input plus `answers`.
- `answerQuestion` with `nil`, or a `decide` with `deny`, skips it. The reply is a deny with the message `The user skipped the question`.
- A `decide` with `allow` is refused. An allow without answers would answer nothing.
- The phone never answers a question.

## Trust questions

An agent asks before it works in a folder it has not seen. Accepting lets that folder's own hooks, MCP servers and permission rules run. The host never answers such a question by itself (`Sources/MCHost/Engine/HostEngine+Trust.swift`).

- The session shows `SessionInfo.trustPrompt` (`.folder` or `.hooks`).
- `ClientMessage.answerTrustPrompt` is the user's answer. From a laptop, a yes needs a presence proof.
- For Claude Code the host presses the dialog's own answer, and only if that dialog is still on screen.
- A Codex dialog is never given a key. Its card sends the user to the terminal.

## What the user sees

- `decisionCreated` adds a card to the inbox.
- `decisionResolved` with `decidedBy: .rule`, or with no `decidedBy` (expired), shows in "Decided for you". The user's own decisions (`.user`, `.phone`) are kept in `AppModel.decided` but not listed: `DecidedRowModel.isAutomatic` filters `decidedRows`, and the sidebar count is `decidedRows.count` (`Sources/MCUI/Model/AppModel+Derivation.swift`).
- `AppModel.capped` keeps at most `decidedLimit` (200) of each kind, so the user's decisions never push rule decisions out of the feed.
- `DecisionRecord.ruleReason` is the reason on the card. A question's is `HostEngine.questionReason(agent)`, "Claude asks you" or "Codex asks you", and its headline names the session's agent too (`Headline.question`). The phone push for a question names no agent: "PROJECT · a question for you · answer in the app".

The manual describes the cards: [../manual/README.md](../manual/README.md).

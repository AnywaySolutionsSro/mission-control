# Rules engine and decisions

An agent asks before it uses a tool. The host answers from deterministic rules where it can. Everything else becomes a pending decision that waits for the user.

- The rules live in `Sources/MCCore/`. They have no I/O beyond `stat` and reading a gitfile.
- The decision flow lives in `Sources/MCHost/Engine/HostEngine+Approvals.swift` (arrival), `HostEngine+Deciding.swift` (deciding, delivery, expiry), `HostEngine+Messages.swift` (dispatch) and `HostEngine+Phone.swift`.
- What a request becomes, and what a resolved decision sends back, is decided by `ApprovalBroker` (`Sources/MCHost/Drive/ApprovalBroker.swift`), which is pure. See [session-engine-structured.md](session-engine-structured.md#approval-broker).

A request reaches the host only through an agent's own protocol: an `AgentEvent.approval` of the session's live driver. There is no hook relay: Octopod installs no hooks of its own and has no hook socket.

## The fail-safe rule

Nothing allows on an error.

- `RuleEngine` returns `.escalate` or `.undecided` for anything it cannot model.
- An allow is written to an agent only for a rule's `.allow` or an explicit decision on a pending record, and only after that record is stored (`HostEngine.answerAtOnce`, `HostEngine.decide`).
- A store failure, an announce failure, a decision nothing holds and a request that cannot be held never produce an allow: the request stays unanswered, is denied, or expires.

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

| Mode | Claude Code (`ClaudeLaunch.modeValue`) | Codex (`CodexLaunch.policy`) |
|---|---|---|
| `rules` | `--permission-mode default` | approval `on-request` |
| `acceptEdits` | `--permission-mode acceptEdits` | approval `on-request` |
| `plan` | `--permission-mode plan` | approval `on-request`, read-only, plan collaboration |
| `bypass` | `--permission-mode bypassPermissions` | approval `never` |

- Codex always runs in its workspace-write sandbox, or read-only (plan mode, an untrusted folder). No mode leaves the sandbox ([codex-app-server.md](codex-app-server.md#launch-and-policy)).
- A Codex session in `bypass` still asks about each MCP tool call. Codex marks every such call as the user's alone to allow, and it reaches the user: no mode answers for the user.
- A Claude session in `bypass` still asks about its protected folders. Those requests go through the rules and reach the user.

## The decision flow

`HostEngine.approvalArrived` handles one `ApprovalRequest` of a live agent. `ApprovalBroker.dispose` says what it becomes.

### Answered at once

A rule's allow and a form the app cannot show (declined, `form not supported`) need nobody (`answerAtOnce`).

1. The record is built from `ApprovalBroker.shown` and stored: `allowed` only when the answer is an allow, `denied` for any other answer, `decidedBy: .rule(name)`.
2. `decisionResolved` is emitted. It shows in "Decided for you".
3. The answer is written with `AgentSession.answer`.

If the record cannot be stored, the request is denied (`Octopod could not record this request, so it was denied.`) and the conversation gets a notice saying so. An answer that cannot be written is logged and leaves a notice too (`HostEngine.ruleAnswerLostNotice`): the agent may still wait. Notices are timeline items with ids starting `octopod-approval-` (`HostEngine.note`).

A rule never allows under a request id the user is deciding (`PendingApprovals.holds`). The card shown under that id expires with `cancelled: the agent asked again`, and what the agent asks under it now is denied and recorded under the rule name `request-id-reused`.

### Asked

Everything else becomes a pending decision (`ask`).

1. **Hold.** `PendingApprovals.add` holds the request under a new decision id. Only a held request is ever shown.
   - `.replaced`: the agent used the request id again. The earlier decision expires (`cancelled: the agent asked again`).
   - `.full` (64 pending in the session) or `.invalid` (an id that is empty or over 128 bytes): the request is denied and never shown as decidable. It is recorded as denied under the rule name `request-not-held` (`declineUnheld`).
2. **Record.** A `DecisionRecord` is built from the broker's `DecisionDraft`: headline (at most 120 characters), detail (cut to 16 384 bytes, `Headline.maxDetailBytes`), `notes`, `ruleReason`, and the question, plan or form. A request the user cannot see in full (`DecisionDraft.denyOnly`) is stored with `detailTruncated`, so no client offers Approve for it. The record's `requestId` is its own id: the agents' request ids repeat across sessions. A plan, a question or a form whose text holds a control character other than a line break or a tab is deny-only (`ApprovalBroker.hidesText`): cleaning drops a complete escape sequence together with the text inside it and does not report a cut, so the card would show less than was sent.
3. **Announce.** `decisionCreated` is emitted, the session becomes `waitingOnMe`, and the phone is told (`notifyPhone`).

If the record cannot be stored or announced, the request is no longer held and is denied, with a notice in the conversation. A record that was stored but not announced expires with `host could not announce the decision`: nobody may decide what no client saw.

`ruleReason` is the escalate reason, `not covered by rules` (`HostEngine.undecidedReason`), `asks to run outside the sandbox`, `asks for more permissions`, `a request the app cannot show in full`, `the plan needs your approval`, `an MCP server asks you`, or "Claude asks you" / "Codex asks you" for a question.

### Deciding

`ClientMessage.decide` and `answerQuestion` reach `HostEngine.decide(id:_:)` with a `DecisionWish`: the verdict, the note, `scope`, `form`, `switchMode`, a question's answers and who decides. The phone's verified reply reaches the same method as `.phone`.

1. The record is read. An unknown id is `unknown decision`. A record that is no longer pending is returned to that client only, as it is, and nothing changes: the first decision wins.
2. `PendingApprovals.take(decision:)` removes the request the decision holds. The session and the request are the ones it was held with. A pending record that holds none (no live agent waits on it) expires, and the answer is `unknown decision`.
3. `settlement` works out what the wish comes to:
   - A deny is always possible. A question's deny is a skip (`The user skipped the question`).
   - An allow of a question needs answers (`answerQuestion`) that fit it (`QuestionPrompt.validated`).
   - An allow of a record marked `detailTruncated` is refused: it can only be denied.
   - An allow of a form with fields needs values. Missing values are refused, never read as an empty form.
   - The live request is read again (`ApprovalBroker.matches`). It must still match the record's tool name, detail and notes, the session note included when the record offered the session. A request that changed since it was shown (a link on an edit's path now leads elsewhere) is **denied**: the record is stored as denied by the rule `changed-since-shown`, with a reason the user reads, and the agent gets a deny.
   - `ApprovalBroker.answer` then gives the answer for the decision as it would be stored. It honours `scope: .session` only when the card offered it with its rule text (otherwise the allow is given once, and the reply to the client that asked carries `HostEngine.onceOnlyNotice`, code `unsupported`, which the client shows as an info toast), a mode switch only with a plan and never into `bypass`, and form values only when they fit the form's fields. No answer means the wish does not fit.
4. A wish that is refused leaves the decision pending and held. The reply is the error followed by the pending record (`decisionResolved` with status `pending`, for that client only), so its card comes back at once.
5. Otherwise `Store.settle` stores the resolution. If the stored record does not have the status this decision asked for (another writer resolved it first), that record is returned and nothing is written. Else `decisionResolved` is emitted and the session's status is settled, and only then is the answer written (`deliver`). If the store fails, nothing is written and the decision stays pending and held.

The user's note is cleaned with `TextSanitizer.plain` and cut to 500 characters (`HostEngine.maxMessageLength`). A form's values and a question's answers are never part of it.

### Delivery

`AgentSession.answer(_:digest:with:)` writes the answer for the request id that was taken, in the session it was held for, and names the request by its digest (`ApprovalRequest.digest`): Claude's is a digest of the request's line, Codex's a number counted per request shown. A driver refuses an answer whose digest is not the open request's (`refused("request changed")`), so an answer made for one request never reaches another the agent sent under the same id meanwhile.

- A plan approved with `switchMode` is allowed first. The engine then asks the agent for the mode (`AgentSession.apply(.mode)`), and moves the session's stored mode only when the agent took it. A switch that fails leaves a notice in the conversation (`HostEngine.modeSwitchFailedNotice`); the plan stays approved.
- When the write fails, the client that decided gets `the answer did not reach the agent`. The resolved record never changes.
- A driver's `refused("already answered")`, `refused("unknown request")`, `refused("answer pending")` and `refused("request changed")` mean the request is closed (`HostEngine.closedRequestCodes`): nothing more happens.
- After any other failure the agent may still wait, so the request is asked again as a new decision, unless its driver already asked again (`PendingApprovals.holds`). It is always asked, never answered by a rule, even if a rule would by now allow it (`ApprovalBroker.dispose(mustAsk:)`, reason `asked again: your answer did not reach the agent`).

### What an older client may approve

`HostEngine.notesRefusal` runs before a `decide` is handled. An allow of a record with `notes` is refused unless the connection announced `ClientFeature.notesCards` in its `hello`: a client that does not draw notes shows the detail alone, so its Approve would approve more than its user saw. `ControlServer` keeps the announced features on the connection's `ClientOutbox`. The decision stays pending and goes back to that client; it may still deny.

From a laptop, approving a request the rules escalated needs a presence proof, which also covers the approval's scope, mode switch and form values. So does any allow "for this session". A plain allow of a request that is merely `not covered by rules` does not. See [presence-and-phone.md](presence-and-phone.md).

### Expiry

A pending decision expires, never silently allows:

- the agent withdrew the request (`cancelled: the agent withdrew the request`) or asked again under its id;
- the turn ended (`cancelled: the turn ended`) or the user interrupted it (`cancelled: the turn was interrupted`, `HostEngine.interruptTurn`: everything pending of the session is let go of and expires first, then the driver's `interrupt()` is called, so a decision that arrives while the interrupt is under way finds nothing to answer);
- the agent's process is gone (`cancelled: the agent is not running`);
- its session ended or was retired (`HostEngine.expirePending`, `session ended`);
- the host could not announce it;
- the host started: every decision left pending by an earlier run expires (`HostEngine.recoverSessions`). See [resilience.md](resilience.md#pending-decisions-across-a-restart).

After any of these a `decide` for it returns the expired record and writes nothing.

## Questions

An agent's question (`AskUserQuestion`, Codex `requestUserInput`) is a question, not a permission (`Sources/MCProtocol/Questions.swift`).

- It becomes a pending decision that carries a parsed `QuestionPrompt`, whatever the rules or the permission mode say.
- `QuestionLimits` bounds it: at most 4 questions with 4 options each.
- `ClientMessage.answerQuestion` with answers that fit resolves it as allowed and sends `.answers` to the driver. The driver receives the answers as the user gave them; it checks them again and cleans every one but a secret, which reaches the agent as typed.
- A secret answer (`QuestionItem.secret`) is stored and announced as `(hidden)` (`HostEngine.withoutSecrets`). It is in no record, event, reason or log line.
- `answerQuestion` with `nil`, or a `decide` with `deny`, skips it.
- A `decide` with `allow` is refused (`a question is answered, not approved`). An allow without answers would answer nothing.
- A question the app could not read has no prompt: it can only be skipped.
- The phone never answers or skips a question.

## Who can answer

Only `HostEngine.decide` writes a user's answer, and only three callers reach it: a client's `decide`, a client's `answerQuestion`, and `decideFromPhone` after `PhoneApprovals` verified a token. The supervisor's tools have no path to it: `SupervisorAppAccess` is a set of reads.

## Trust questions

An agent asks before it works in a folder it has not seen. Accepting lets that folder's own hooks, MCP servers and permission rules run. Nothing in Octopod answers such a question: the host types into no pane and reads no screen.

- A trust question is answered in a terminal ("Open in terminal", [client-structured-sessions.md](client-structured-sessions.md#terminal-hand-off)), or, for Codex, by **Trust this folder in Codex** in New session: on the user's click, Codex itself records the trust ([codex-app-server.md](codex-app-server.md#asking-codex-to-record-trust)). Octopod never answers one on its own.
- For Codex in an untrusted folder the session runs read-only and shows the `untrustedFolder` banner ([codex-app-server.md](codex-app-server.md#launch-and-policy)).
- The terminal engine's `ClientMessage.answerTrustPrompt` is still read from an older client and refused with "not available" (code `unavailable`). `SessionInfo` has no `trustPrompt` any more; an older host's key is ignored.

## What the user sees

- `decisionCreated` adds a card to the inbox.
- `decisionResolved` with `decidedBy: .rule`, or with no `decidedBy` (expired), shows in "Decided for you". The user's own decisions (`.user`, `.phone`) are kept in `AppModel.decided` but not listed: `DecidedRowModel.isAutomatic` filters `decidedRows`, and the sidebar count is `decidedRows.count` (`Sources/MCUI/Model/AppModel+Derivation.swift`).
- `AppModel.capped` keeps at most `decidedLimit` (200) of each kind, so the user's decisions never push rule decisions out of the feed.
- `DecisionRecord.ruleReason` is the reason on the card. A question's is "Claude asks you" or "Codex asks you", and its headline names the session's agent too (`ApprovalBroker.dispose`). The phone push for a question names no agent: "PROJECT · a question for you · answer in the app".

The manual describes the cards: [../manual/README.md](../manual/README.md).

## Approval cards: plans, forms and scope (client)

> Structured sessions (spec §5, §8, §8a). This page covers the client side that exists
> today. The host does not send plans, forms or scoped requests yet; task I2 wires them.

### Where a pending decision is drawn

`InlineApprovals` (`Sources/MCUI/Views/Session/InlineApprovalCard.swift`) draws the shown
session's oldest pending decision as one of four cards, by what the record carries:

| Record | Card |
|---|---|
| `question` | `QuestionCardView` (`Views/Questions/QuestionCardView.swift`) |
| `plan` | `PlanApprovalCard` (`Views/Session/PlanApprovalCard.swift`) |
| `form` | `FormCard` (`Views/Session/FormCard.swift`) |
| anything else | `InlineApprovalCard` |

Plan and form cards are keyed by the decision id, so state typed into one never carries over
to the next. In the Inbox, `DecisionCard` (`Views/DecisionCard.swift`) shows a plan or a form
with **Review in session** instead of Approve.

### Plans

`PlanCardModel` (`Sources/MCUI/Model/Questions/PlanCardModel.swift`) renders the plan through
`MarkdownRenderer` and then strips every `.link` (and its underline): nothing in a plan can be
clicked. The URL text stays visible.

Approve needs the whole plan to have been on screen (`AppModel.canApprove(id:)`):

- `rendersInFull` (`PlanCardModel`) asks the real renderer. Cheap filters come first: at most
  16 KiB, 200 lines and 2 000 characters per line; no whitespace but ASCII spaces and line
  breaks; no hidden character (`CardText.revealLines`); no Character that fuses an ASCII scalar
  with others except as a leading letter or digit (`fusesASCII`: a prepended letter or a
  combining mark joined to `[`, `` ` ``, `\` or `&`); no scalar that canonically stands for
  ASCII syntax (`decomposesToASCII`: U+1FEF, U+037E, U+212A, U+226E, U+226F, U+2260, which
  Swift's `Character ==` equates with ASCII and Foundation does not); and every line in the
  allow-listed grammar
  of `PlanGrammar` (`Sources/MCUI/Model/Questions/PlanGrammar.swift`). The grammar admits blank
  lines, ASCII indentation, `> ` quotes, headings whose text `MarkdownLine.heading` reads back
  unchanged (no empty heading, no closing `#`s), list items as `MarkdownLine.listItem` classifies
  them (bullets; `N. text` only, never `N)` or a bare `N.`, numbered 1 then one more at the same
  indentation, at most three levels), code fences whose parsed info string
  (`MarkdownLine.Fence.info`) is empty or one language word, code spans, plain `**…**`/`_…_`,
  and otherwise only letters, digits, ASCII space and `PlanGrammar.plainPunctuation`, with no
  word over 120 characters.
- Then the plan is rendered (`MarkdownRenderer.cache`) and `PlanFidelity.showsAll`
  (`Sources/MCUI/Model/Questions/PlanFidelity.swift`) is the authority. The drawn text
  (numbered items' labels, the inline characters of runs the renderer did not mute, and code
  language and text; a link's muted address, `[image: …]` and the truncation notice are the
  renderer's own and left out) must equal, scalar for scalar with whitespace aside, the
  source's non-whitespace scalars without block and inline markup: an exact alignment, where
  any extra drawn scalar is a miss. The drawn `N.` labels, from lists of either kind, must equal
  the source's, in order. The grammar and this check compare backticks and emphasis marks by
  scalars, never by `Character ==`. Answers are remembered by the SHA-256 of the plan's UTF-8
  (`PlanFidelityCache`, 32 plans), never by `String`, whose `==` merges canonically equivalent
  texts; a plan is rendered and checked once, and a 190-item, 13 KiB plan takes about 45 ms in a
  debug build.
- Everything else (links, references, images, tables, HTML, entities, escapes, other emphasis,
  anything the renderer reshapes) needs **Open full plan**.
- The card marks the plan seen (`notePlanShown(id:)`) only while its window is the key window
  (`controlActiveState == .key`, checked on appear, on every change of it, and whenever the
  mark is dropped). Mounting the card in a background window marks nothing. A record that
  changes drops the mark (`rebuild` keeps `openedDetails` only for unchanged records), and a
  card still on screen in the key window sets it again, even when the plan text is the same.
- Otherwise the card offers **Open full plan** (the source, revealed line by line), and opening
  it marks it seen.
- A plan the host cut (`detailTruncated`), or whose source is cut even in the opened well
  (`sourceFits`), is deny-only.

The menu bar never approves a plan or a form: `DecisionCardModel.decidedOnItsCard` makes
`canApproveInline` false, so it offers Open instead. The actions are
`approvePlan(id:acceptingEdits:)` (`switchMode` `nil` or `.acceptEdits`) and Keep planning,
which opens `ReplyField` and sends `decide(.deny, message: note)`.

### Forms

`FormCardModel` (`Sources/MCUI/Model/Questions/FormCardModel.swift`) is a value. Labels and
choices are sanitized for display, but keys and choice values are kept exactly as the server
sent them. A form is complete (`isComplete`, `FormCardModel.fits`) only when the card shows all
of it uncut:

- at most 24 fields, with distinct keys of 1–128 UTF-8 bytes;
- between 1 and 24 choices per choice field, each value at most 1 KiB;
- no text the card would cut where it draws it (message 600, URL 240, each label, the key
  standing in for an empty label, and each choice 120): decided by the sanitizer's own result
  (`CardText.plainFits`), so its byte cap (four bytes per Character) and its bounded read of
  five scalars per Character count as cuts, not just the Character count.

Otherwise it can only be declined.

A field of a kind this version does not know (`FormField.Kind.unknown`) is shown as
unsupported and never filled in or sent. If it is required (`FormPrompt.canBeAccepted` is
false), the form is decline-only: there is no Submit, `canApprove` is false, `validates` refuses
any values, and the card's chip explains why (`FormCard.declineOnlyReason`). An optional one is
left out of the answers.

`answers` is `nil` while a required field is empty or a number is not a plain decimal
(`FormCardModel.number`: digits, an optional leading `-` and fraction, within ±2^53; no hex,
exponent, `inf` or `+`). A switch always has a value, and an empty optional field is left out.
Choices whose labels clean up to the same text are numbered ("main · 2"), with numbers chosen so
that no two labels on the card are ever the same.

What the user enters is kept in the model per decision (`AppModel.formDrafts`, through
`updateForm(id:_:)`), so a rebuilt card keeps it. A draft remembers the `FormPrompt` it was made
for and is used only while the record carries that same prompt; `rebuild` keeps a draft only
for such a form, or while its verdict is in flight (`keptFormDrafts`). `submitForm(id:)` sends `decide(.allow, form: answers)`. Form fields report editing
as `TextInput.formField`. Fields are laid out by position, so a decline-only form that repeats
a key still draws.

### What `decide` admits

`AppModel.decide(id:verdict:message:scope:form:switchMode:)` (`Model/AppModel+Intents.swift`)
checks the extras against the record (`AppModel.admitted`, `Model/Questions/AppModel+Approvals.swift`)
and refuses the verdict on any mismatch:

- A deny carries no extras; any extras passed are dropped.
- `scope: .session` is sent only when `offersSessionScope` is set.
- An allow on a form must carry values that `FormCardModel.validates`: only the form's keys,
  each of its field's kind, and every required field. Values on a record without a form are
  refused.
- `switchMode` is accepted only on a plan, and only `.acceptEdits` or `.rules` (never `bypass`).

While the link is coming back, a verdict that carries extras, or an allow on a plan or a
form, is not queued. A toast asks the user to wait for the reconnect. The offline queue keeps
only plain verdicts. The cards' offline chip (`ApprovalOfflineChip`) says which action needs a
connection instead of promising to send it later.

### Resolving

`decide` sets `inFlight` and removes the card in the same call that sends the message.
`isResolving(_:)` reads it. A `decisionResolved` that still says pending brings the card back.
A verdict refused there (one that cannot wait for the link) leaves the reply draft and the
selection as they were.

A question's draft and a form's draft are kept while their verdict is in flight.

`InFlightVerdict` keeps the record the verdict was given on and whether it is `resendable`: a
plain verdict with no scope, form values, mode switch or presence proof, on a record that is
not a plan or a form, and not a question's answers. When a snapshot after a lost link still
lists the decision, `retryLostVerdicts` re-sends it once only if it is resendable, the record
is unchanged and `admitted` still accepts it. Otherwise it is never sent again: the card comes
back with its form or question draft, a note it carried (Keep planning, a reply) is the reply
draft again unless another reply is open, and the toast "couldn't send — try again" asks the
user to decide again. The offline queue applies the same check when a snapshot arrives
(`dropChangedVerdicts`): a queued verdict whose record the host now lists changed is dropped
and its card comes back. A verdict that leaves the queue on a plan or a form is not resendable.

### Keys

`ApprovalIntent` (`.allow` `y`, `.deny` `n`, `.allowForSession` `a`) names what each card action
does. Cards expose their intents (`PlanApprovalCard.approveIntent`, `ScopeControl.sessionIntent`,
and so on), so the key hints can come from one table. `performApproval(_:)` acts on the card the
decision keys target:

- `n` opens the note field.
- `a` allows for the session only where that is offered. Elsewhere it does nothing, and it never
  falls back to a plain allow.
- On a plan or a form, `a` only focuses the card. On a form, `y` does too.
- `y` approves a plan only in the Sessions area, on the card that shows it, once it was seen.
- Today's `a` key (`KeyIntent.approve`) also only focuses a plan or a form.

The key router (task U6) binds `y`, `n` and `a` to `performApproval`.

`focusCard(id:)` selects the decision and, only when no text input has the keyboard
(`isTextInputFocused`: the composer, any field, the supervisor panel), sets the one-shot
`cardFocusRequest`. Changing area, session or project, a text input gaining focus, or the
composer taking the keyboard withdraws it. The form card consumes it (`takeCardFocus(id:)`, which refuses again if the
user started typing since) and moves the keyboard to its first typed field (`firstTypedKey`). A
card never takes the keyboard because the selection moved onto it. The Submit pill shows "↩" only
while a form field has the keyboard, which is when Return submits.

### Secrets

`QuestionItem.secret` becomes `QuestionCardModel.Section.secret`:

- **While answering:** the answer is typed into a `SecureField` (`QuestionOtherField`).
- **In the conversation:** the answer reads "Answered (hidden)".
- **In logs and debugging:** `QuestionDraft`'s `description`, `debugDescription` and
  `customMirror` show whether each section has text, never the text itself.

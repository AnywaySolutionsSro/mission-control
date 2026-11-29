# Codex app-server: the wire subset

> This area is being rebuilt (structured sessions, spec
> `docs/superpowers/specs/2026-11-29-structured-sessions-design.md` §4.3, §7.2, §7.3). Today the
> code holds the wire layer, the event mapper and the session driver (`CodexSession`). The
> engine does not start one yet, and commands, file search, history and the queue come next.

A structured Codex session runs one `codex app-server` per session over stdio. Each line is
one JSON-RPC 2.0 message without the `jsonrpc` member. The code is in
`Sources/MCHost/Agents/Codex/AppServer/`.

| File | What it holds |
|---|---|
| `JSONRPC.swift` | `JSONRPCMessage` (request, notification, result, error), `JSONRPCID`, the decoder and the encoder |
| `CodexWire.swift` | policy enums (`CodexApprovalPolicy`, `CodexSandboxMode`, `CodexSandboxPolicy`, `CodexCollaboration`), `CodexInput`, `CodexItemStatus`, `WireField` |
| `CodexWire+Items.swift` | `CodexThreadItem` (the schema's `ThreadItem`) and its payload structs |
| `CodexWire+Requests.swift` | `CodexServerRequest` (what app-server asks Octopod) and `CodexApprovalDecision` |
| `CodexMethod.swift` | `CodexMethod`: every request Octopod can send, with its name and params |
| `CodexLaunch.swift` | the launch line, the per-mode policy, the `config` map and the terminal resume line |
| `CodexVersionGate.swift` | the supported Codex minor (`0.172`) |
| `CodexEventMapper.swift` | `CodexEventMapper`: turns, the process ending, errors, usage, MCP servers, notices, hooks |
| `CodexEventMapper+Items.swift` | `ThreadItem`s as timeline rows, live and from history |
| `CodexEventMapper+Streams.swift` | deltas, plans and the turn's diff |
| `CodexEventMapper+Requests.swift` | server requests as approvals, and the automatic refusals |
| `CodexUsage.swift` | rate-limit windows and context use |
| `CodexShown.swift` | the text bounds (`CodexShown`) and the bounded table (`CodexRecentTable`) |
| `CodexSession.swift` | `CodexSession`: the actor, its line pump, its end and its log |
| `CodexSession+Start.swift` | `start()`, what a failed start does to the process, and the reads a restore finishes live |
| `CodexSession+Resend.swift` | messages an earlier host wrote (`CodexSentMessages`), and its requests that have no answer yet |
| `CodexSession+Handshake.swift` | the handshake, the folder-trust check and the catalog |
| `CodexSession+Turns.swift` | messages, steers, interrupts, settings, and the request plumbing with its deadlines |
| `CodexSession+Requests.swift` | the answers to app-server's requests |
| `CodexSession+Restore.swift` | restoring a session from its broker's journal (`fold`, `restore(from:)`) |
| `CodexSession+Durable.swift` | a session under a broker: write ids, `detach`, the pin, `checkpoint`, a full journal; the `DurableSession` conformance |
| `CodexLaunch+Broker.swift` | the ephemeral prefixes, the checkpoint rule and the end of the handshake, for the broker |
| `RPCCorrelator.swift` | Octopod's open requests by id, each with a deadline |
| `CodexTrust.swift` | `CodexTrust`: whether Codex trusts a folder, read from `config/read` or the config's text |

The bounded event queue (`AgentEventQueue`) and `BoundedWork` are shared with the Claude driver: `Sources/MCHost/Drive/AgentEventQueue.swift`.

## Decoding

Every inbound line is untrusted.

- `JSONRPCMessage.decode` accepts only an object of one of the four shapes. Any of these decodes to `nil`:
  - a line over 8 MiB, a line that is not JSON, or invalid UTF-8;
  - an id that is not an integer below 2^53 or a string of 1–128 bytes;
  - a response with both `result` and `error` (or neither);
  - a call (`method`) that also carries `result` or `error`.

  Only an error may have no id. Very deep nesting is refused by `JSONDecoder`.
- `WireField` bounds ids and lists, not free text:
  - Every id in the subset is read with `WireField.id`, so it is 1–128 bytes. That covers thread, turn, item, approval, elicitation, client, process and subagent-thread ids, JSON-RPC string ids, and the ids of unknown items.
  - An over-long or empty optional id reads as missing. A required one drops the item or makes the request unsupported.
  - A list keeps at most 512 elements. Every list in the subset is read this way: user-message content, patch changes, subagent receivers, available decisions, questions and options.
  - Free text (commands, messages, output, diffs) is kept as sent. Only the transport's 8 MiB line bound applies, and the mapper sanitizes and cuts it before it is shown.
- `CodexThreadItem.decode` returns `nil` without a `type`. It also returns `nil` for a known
  type that lacks its id or a required field. An unknown type is `.unknown(type:id:)`, which
  the mapper skips. An unknown status is `.unknown`. A member of the wrong type counts as
  missing.
- `CodexServerRequest.decode` understands five requests: command, file-change and
  permissions approvals, MCP elicitations and `request_user_input`. Every other method is
  `.unsupported(method:)`, and so is a malformed request of one of the five. The event mapper
  answers an unsupported request itself: with a JSON-RPC error, or with `denied` for the
  legacy `execCommandApproval` and `applyPatchApproval`. It never answers with an allow.
- A command approval keeps what widens the command, so the card can show it and the broker can escalate it:
  - `kind`, which is `command` when absent;
  - `additionalPermissions`: the file-system profile as sent, and `network.enabled`;
  - `networkApprovalContext`: the host, and a protocol that is one of `http`, `https`, `socks5Tcp` and `socks5Udp`.
- A command approval decodes as `.unsupported` (fail closed) in any of these cases:
  - it names neither a command nor a host (a blank command counts as none);
  - its `networkApprovalContext` is present but unreadable (a blank host, or an unknown protocol);
  - its `additionalPermissions` is present but has the wrong shape.

  `{"fileSystem": null, "network": null}` reads as "asks for nothing more".
- Amendment decisions in `availableDecisions` are dropped when the request is decoded.
  `CodexApprovalDecision` has only `accept`, `acceptForSession`, `decline` and `cancel`.

## Sending

- `JSONRPCMessage.request(id:_:)` takes a `CodexMethod`, so only a listed method can be
  sent. `CodexSession.call` takes requests only in that form, never as a bare
  `.request(id:method:params:)` with a method string. The rule of spec §7.2 holds only while
  that is the one door. The writers of spec §7.2 are not cases: config, plugin, skills-config, account
  logout, memory reset, `fs/*`, `command/exec`, `process/spawn` and `thread/shellCommand`.
  `CodexMethodTests` checks the whole list of names. Its exhaustive switch over every case
  fails to compile when a new case has no sample.
- `encoded()` writes keys in sorted order and ids as integers. It returns `nil` for a value
  that has no JSON form (an infinite number), so such a message is never written.
- Every `turn/start` carries `collaborationMode`, `approvalPolicy` and `sandboxPolicy`, and
  always the model. `collaborationMode.settings` requires the model, so `CodexTurnParams.model`
  is not optional: the driver passes the thread's model from its start or resume result.
  `turn/start` and `turn/steer` carry the client's message id as `clientUserMessageId`, and
  Codex echoes it on the `userMessage` item.
  `thread/start` and `thread/resume` both send the policy and the `config` map, because Codex
  keeps neither across a load. A resume's own members (`threadId`, `excludeTurns`) never
  overlap the policy's: a precondition checks that, and the policy is written last. `thread/resume` sends `excludeTurns: true`. History is then read
  with `thread/turns/list`, oldest first, with every item (`sortDirection: asc`,
  `itemsView: full`).
- `thread/fork` loads the copy read-only with `on-request`. The forked session resumes it with
  its own policy.
- `account/login/start` always asks for `chatgpt` (the subscription), never an API key.

## Launch and policy

- The launch line is `codex app-server -c check_for_update_on_startup=false`. The user's own Codex
  hooks run by default, as in their terminal. `hooksEnabled: false` is the off switch. It
  adds `--disable hooks` to the process and `features.hooks: false` to every thread's
  `config`. `CODEX_HOME`, `OPENAI_API_KEY` and `CODEX_API_KEY` are removed from the child's
  environment, even though the environment builder already removes them.
- `CodexLaunch.policy(mode:folderTrusted:)` follows spec §4.4:

  | Mode | Approval | Turn sandbox | Thread sandbox | Collaboration |
  |---|---|---|---|---|
  | rules, acceptEdits | on-request | workspaceWrite | workspace-write | default |
  | plan | on-request | readOnly | read-only | plan |
  | bypass | never | workspaceWrite | workspace-write | default |

  An untrusted folder is read-only with `on-request` in every mode (spec §7.3), because a writable
  load there makes Codex record the folder as trusted in `~/.codex/config.toml`. Network
  access is always off.
- `terminalResume` is `codex resume -- <threadId>`. The `--` keeps the id from being read as an
  option.

## Version gate

`CodexVersionGate.check(versionOutput:)` passes only `0.172.x`. Any other version fails with
`AgentFailure.versionUnsupported(found:supported:)`, and output with no version fails with
`found: "unknown"`. `check(userAgent:)` reads the version right after the client name in
`initialize`'s `userAgent` (`octopod/0.172.0 (…)`), for every process.

## Upgrading Codex

`scripts/codex-schema.sh <scratch dir>` generates the schema with
`codex app-server generate-json-schema --experimental`. Codex runs with an empty `CODEX_HOME`
inside the scratch dir. The script prints the definitions listed in `scripts/codex-subset.txt`.
Diff the output of two Codex versions, then update the wire types and
`CodexVersionGate.supported` together.

## Event mapper

`CodexEventMapper` is a pure value, one per session. The session feeds it every decoded
message in order and passes the clock in. It returns `AgentEvent`s and holds no reference to
the engine, the store or the transport.

| Call | What it does |
|---|---|
| `map(_:at:)` | the events of one notification or server request; a response maps to nothing |
| `threadOpened(_:mode:subscription:)` | `ready` and `metrics` from a `thread/start` or `thread/resume` result |
| `history(_:at:)` | the rows of `thread/turns/list` pages, through the same item mapping |
| `limitsReported(_:at:)` | `limits` from a rate-limit snapshot (the session's read at the start) |
| `serversListed(_:)` | `mcp` from every entry of `mcpServerStatus/list` |
| `takeReplies()` | the refusals of requests that were not shown; the session writes them after every `map` |
| `automaticReply(to:id:)` | what such a refusal is for one request (`map` queues it itself) |
| `takeRequest(_:)` | hands an open request to the session to answer, once |
| `processEnded(_:at:)` | closes everything; `exited` is the last event |
| `activeTurnId`, `threadId`, `model` | what `turn/steer`, `turn/interrupt` and `turn/start` must name |

### Threads and turns

- `threadOpened` returns nothing unless the thread id is a UUID (36 characters), which is how
  Codex names a thread. The id later reaches `codex resume` and file paths. The model and the
  CLI version are kept only when they pass `LaunchRecord.isSafeOption`.
- Once the thread is known, a notification that names another thread (a subagent's) is
  skipped. A server request is shown whatever thread it names, because nothing else would
  answer it.
- A turn runs from `turn/started` to the `turn/completed` that names the same turn. A
  `turn/started` for another id ends the running turn as interrupted first. An error reported
  between turns is not the next turn's failure.
- When a turn ends, every tool call still running is emitted as failed, then every open
  request of that turn is withdrawn, then `turnEnded` follows. `completed` and `failed` are
  read from the turn's status. Any other status is `interrupted`.
- A failed turn's kind comes from `codexErrorInfo`: `unauthorized` is `auth`,
  `usageLimitExceeded` is `usageLimit`, `contextWindowExceeded` is `context`, anything else
  `other`. The `error` notification says it early: `notice(.authRequired)`, or `limits` with
  `rejected`. An error with `willRetry: true` is not a failure.
- `TurnEnd.startedByAgent` is always false. The mapper cannot tell who started a turn.
- `processEnded` closes running tool calls, withdraws every open request, ends the turn as
  interrupted and emits `exited` with the stderr tail cleaned. Nothing maps after it.

### Items

One item id shows one kind of row. An id is 1 to 128 ASCII letters, digits, `.`, `_` and `-`,
and never starts with `octopod-` (the host's own rows). An item whose id was already used
for another kind of row is dropped, so the agent cannot replace the user's message or turn a
tool row into text. The mapper remembers the last 4 096 ids.

| Item | Row |
|---|---|
| `userMessage` | a user message. With a UUID `clientId` its id is that UUID in lower case, and `inputState(delivered)` is emitted once |
| `agentMessage`, `exitedReviewMode` | assistant text |
| `commandExecution` | tool `Shell`: the command inside the shell wrapper, the end of its output (4 KiB) |
| `fileChange` | tool `Patch`, one row per item: the file or the number of files, the diffs, lines added and removed |
| `mcpToolCall` | tool `mcp__<server>__<tool>` |
| `webSearch`, `imageView`, `collabAgentToolCall` | tools `WebSearch`, `ViewImage`, `Agent` |
| `plan` | plan steps, one per line of the plan's text |
| `contextCompaction`, `enteredReviewMode`, `subAgentActivity` | a notice row |
| anything else | skipped |

- A row is emitted only when it differs from what its id shows now, so `item/started` and
  `item/completed` with the same content emit once.
- A tool call that is running is remembered (at most 256) and keeps the time it started at.
  Past 256, the oldest is emitted as failed.
- A completed item that does not say `completed` is failed. So is a command whose exit code
  is not zero.
- `history` maps every item as completed, so nothing read from history is running. It returns
  rows even when they are unchanged, and it emits no notice and no `inputState`.

### Streams

- `item/agentMessage/delta` becomes `textDelta`, cut to 64 KiB on a scalar boundary. A delta for an item
  that already completed is dropped.
- `item/plan/delta` never becomes `textDelta`. The mapper reads each completed line once
  into a step and emits the steps each time a line completes. A plan that reaches 16 KiB
  stops growing there, so no piece is missing from the middle; the completed item carries it.
- `item/commandExecution/outputDelta` grows the running command's row. The mapper keeps the
  last 8 KiB and replaces the row at most every 50 ms.
- `turn/plan/updated` is one row with the id `plan`, replaced by each update.
- `turn/diff/updated` corrects the line counts of a patch when that patch has one file and no
  other patch of the turn touches it.

### Requests

Every server request is either shown to the user (one `approval`) or refused at once. A
refusal is queued, and the session writes what `takeReplies()` returns after every `map`.
Nothing is left unanswered and nothing is allowed. The `AgentRequestID` of a shown request is
its JSON-RPC id: the number, or `s:` and the string.

| Request | Approval |
|---|---|
| command approval | tool `shell` with `{command, cwd}`; `network_access` when it names only a host |
| file-change approval | tool `apply_patch` with every change and its whole diff, from the turn's `fileChange` item |
| permissions approval | tool `permissions` with `{permissions, cwd, reason}`, always escalated |
| elicitation with `_meta.codex_approval_kind: "mcp_tool_call"` | tool `mcp__<server>__<tool>` with `{message, arguments}`, always escalated |
| other elicitation | a form or a page, built by `FormSchema.prompt` (`Sources/MCHost/Drive/FormSchema.swift`) |
| `request_user_input` | a question, each item with Codex's id and its `secret` flag |

- **What is shown is what is approved.**
  - A command's and a permissions request's working directory is in the shown input.
  - A patch is looked up only when the request names the session's own thread and the turn
    that runs now. An item id alone could name another thread's or an earlier turn's patch.
  - When a `fileChange` item changes after its approval was shown, the approval is declined
    and withdrawn (`approvalCancelled`). The same happens when the mapper no longer
    remembers the patch: it keeps the turn's last 64, and a patch forgotten to make room,
    or one that arrives under an id an open approval already names, loses its approval.
  - An MCP tool approval shows the request's own message, cleaned, next to the tool's
    arguments. Whether `_meta` is Codex's own or passed through from the MCP server is not
    verified, so the request is always escalated: no rule and no bypass session allows it.
  - An elicitation's message is passed on as sent, so `ApprovalBroker` can check with
    `FormSchema.carries` that the form says all of it.
  - A form or page is readable only when the MCP server's name needed no cleaning, is at
    most 64 characters and is not empty. The name is the first line of the decision's detail
    (`From: <server>`), so a look-alike name never matches another server's record.
- **Always escalated:** a command with `additionalPermissions`, a `networkApprovalContext` or a
  kind other than `command`; a patch with `grantRoot`; every permissions request; every MCP
  tool approval.
- **Deny-only (`readable: false`):**
  - a command whose `availableDecisions` is present and lacks `accept`;
  - a command or permissions request whose working directory is not text, or not an
    absolute path of at most 1 024 characters without hidden characters;
  - a patch that is not this thread's and this turn's, was not seen, has an unreadable
    change, a change without a text `diff` or of an unknown kind, is empty, has more than 64
    files, or is over 16 KiB;
  - an MCP tool approval whose names are not shown exactly as sent, whose cleaned message
    is not shown whole (it is cut at 4 KiB), or that also asks for fields or a page;
  - a question list in which any question or option could not be read, or that has more
    than four questions or four options;
  - a form or page `FormSchema` cannot show in full.
- **Session scope** is offered only for a command whose `availableDecisions` lists
  `acceptForSession`. Never when the list is absent, never for a patch, never for an
  unreadable request.
- **Refused at once, not shown:**
  - every `unsupported` request and a command approval of an unknown kind;
  - a request whose id is already open (the request open under that id is withdrawn too,
    because the refusal answers the id);
  - a request past 64 open ones, one whose params are over 64 KiB as JSON, and one with a
    string id that is not plain ASCII.

  The refusal is `denied` for the legacy approvals, a decline for command, file-change and
  elicitation requests, and JSON-RPC error `-32601` for the rest. At most 256 refusals wait
  for the session.
- `serverRequest/resolved` for a request still open emits `approvalCancelled`. The session
  calls `takeRequest` before it answers, so its own answers cancel nothing. `takeRequest`
  drops the request before the answer is written. If the write then fails, the session puts
  the request back and shows it again (see [Answers](#answers)).

### Notices, usage and servers

- `warning`, `guardianWarning` and `configWarning` become `notice(.warning)`: one plain line
  of at most 300 characters.
- `hook/completed` with status `failed`, `blocked` or `stopped` becomes a warning code such
  as `hook-failed: stop`. `AgentNotice` has no case of its own for hooks, so the code travels
  in `notice(.warning)`; a reader tells it by the `hook-` prefix. The event name is kept only when it is one Codex defines. The
  hook's output is never read. `hook/started` emits nothing.
- A compaction is announced once per turn, whether Codex reports it as an item, as
  `thread/compacted`, or both.
- `model/rerouted` becomes `notice(.modelRerouted)` and changes the model later metrics name.
- `CodexUsage.metrics` is the last request's tokens over the model's context window, 0 to
  100, with no cost. `CodexUsage.limits` reads the `primary` and `secondary` windows. It sets
  `rejected` when `rateLimitReachedType` is set or a window is at 100. A window an update
  leaves out keeps its last reading.
- MCP servers are a level: the whole set (at most 128), emitted only when it changed.

### Text

Every string passes through `CodexShown`, which uses `TextSanitizer`:

- `line`: the first non-empty line, plain, 200 characters by default;
- `block`: multi-line text cut at the end (replies 256 KiB, user messages 16 KiB, details 4 KiB);
- `tail`: multi-line text cut at the start (command output, the stderr tail);
- `command`: unwraps `<shell> -lc '<command>'` only when the command has no quote in it.
  Anything else is shown whole.

Two things pass as sent: a message delta, which `LiveTimeline` cleans once joined, and the
input of an approval, which the rules read and the card shows with nothing hidden.

## Session driver

`CodexSession` is an actor and an `AgentSession`. It owns one `AgentTransport`, one
`RPCCorrelator` and one `CodexEventMapper`, and knows nothing of the engine, the store or the
UI. `CodexSession.make(spec:makeTransport:…)` builds the transport spec from
`CodexLaunch.transportSpec` and passes its environment through `AgentEnvironment.scrubbed`
again, so no API key and no `CODEX_HOME` reaches the child whatever the caller passed.
`hooksEnabled` (default true) goes to both the launch line and every thread load.

### Handshake

`start()` runs these steps in order. Step 1 is checked before the process is spawned: a
spec that fails it spawns nothing. Steps 2 to 5 must succeed; on a failure there the process
is stopped before `start()` throws.

| # | Step | Fails with |
|---|---|---|
| 1 | The launch spec: a model and an effort that pass `LaunchRecord.isSafeOption`, a working directory that is an absolute path without hidden characters, a resumed thread id that is a UUID, and no fork | `launchFailed`, `handshakeFailed("thread id")`, `unsupported("fork at launch")` |
| 2 | `initialize` (with `experimentalApi`), then `initialized`. `userAgent` must name Codex `0.172.x` | `versionUnsupported(found:supported:)` |
| 3 | `account/read`. `account.type` must be `chatgpt`. No account emits `notice(.authRequired)` | `apiKeyInUse`; `handshakeFailed("not signed in")` |
| 4 | `config/read` with `includeLayers: true`, only when the spec says the folder is trusted (see [Folder trust](#folder-trust)) | the process ending, or a timeout |
| 5 | `thread/start`, or `thread/resume` for `.resume`, with `CodexLaunch.policy` for the mode and the trust, the spec's model and effort, and the `config` map | `handshakeFailed("unreadable thread")`, `("thread mismatch")`, `("unexpected sandbox")` |
| 6 | `account/rateLimits/read`, `model/list`, `collaborationMode/list`, `skills/list` | nothing: each is optional |

- A fork is not loaded at launch. The engine resumes the thread that `thread/fork` returns.
- A resumed thread must come back under the id that was asked for.
- The thread's reply must report the sandbox that was asked for: `readOnly` in a folder
  that is not trusted and in plan mode, `workspaceWrite` otherwise. Any other one
  (`dangerFullAccess`, say) stops the session.
- The thread's reply is judged when its line is read (`threadLoaded`). `ready` and `metrics`
  go out then, before anything the thread says next. A reply that is not accepted announces
  nothing. `catalog` and `limits` follow after step 6.
- `ready.mode` is the mode that really runs. In a folder that is not trusted, a spec that
  asks for `acceptEdits` runs as `rules`, and one that asks for `bypass` is refused.
- `ready.subscription` is `chatgpt`: nothing else of the account is kept.
- Non-empty `extraDirectories` are not passed on (the wire subset has no parameter for
  them). The session says so with `notice(.warning("codex-extra-directories-ignored"))`.
- A read of step 6 that is refused leaves its part empty. After one that times out, or when
  the process is gone, the rest are not sent.
- The process ending during the handshake fails `start()` with
  `handshakeFailed("process ended")`.
- `account/updated` with an `authMode` other than `chatgpt` stops the session at any time
  with `apiKeyInUse`. Every waiting and later call throws it, and no later line is shown.
- The catalog is built by `CodexSession.catalog`: visible models with a safe id (each
  once, with its safe efforts, at most 16), the enabled skills as commands by name (one
  word, nothing hidden, at most 512), and the modes. `acceptEdits` and `bypass` are offered
  only in a trusted folder, and `plan` only when `collaborationMode/list` names it.

### Folder trust

Codex records trust per folder in the `projects` table of `~/.codex/config.toml`. A
writable thread load in a folder Codex does not trust makes Codex write that trust itself
(spec §7.3). Octopod never reads or writes that file from a session. `CodexTrust` has two
readings:

- `CodexTrust.level(cwd:configRead:)` and `level(cwd:configText:)` follow the design: the
  nearest entry for the folder or one of its parents decides. `configRead` is the result of
  `config/read`; `nil` means it has no `config` object. `configText` is the config file's
  text as the caller read it: at most 1 MiB, a line scan for `[projects."<path>"]` tables
  (the form Codex writes), nothing inside a multi-line string, and any other spelling is
  not recognised. Nothing in `Sources/` calls these two yet.
- `CodexTrust.recordsTrust(cwd:configRead:)` is what the session uses. It reads a
  `config/read` result with its layers, and is true only when all of these hold:
  - the folder is a plain absolute path, written without a trailing slash;
  - a layer of type `user` (the user's own `config.toml`) that is not disabled has a
    `projects` entry whose key is byte-equal to the folder and says `trusted`. A project's
    `.codex/config.toml`, session flags and every other layer never count, so a repository
    cannot declare itself trusted;
  - the merged `config.projects` has the same entry, so no layer overrides it;
  - no other spelling of the folder (`/a/`, `//a`), in the merged table or a user layer,
    says anything else. Another spelling can only veto.

`level` is not a gate for a writable load: it does not look at which layer an entry came
from. In `level`, a path must be absolute without `.` or `..` parts, paths are compared as
written (the caller passes the real path), two spellings of one folder must agree, and
anything unreadable is untrusted.

A session treats its folder as trusted only when both hold:

1. `AgentLaunchSpec.folderTrusted` is true, and
2. `config/read` answers and `recordsTrust` is true for the working directory.

The read can only narrow. A spec that says "untrusted" is not asked about. When the spec
says "trusted" and Codex does not confirm it, the session runs untrusted and emits
`notice(.warning("codex-folder-untrusted"))`.

The session's rule is narrower than the design's "or a parent" on purpose. Codex looks the
folder itself up first, so the folder's own entry is enough whatever else Codex accepts.
Which parents Codex accepts is its own rule (it resolves the Git repository's root), and a
wrong guess would load a writable thread where Codex then records the trust. The cost: a
session in a subfolder or a worktree of a trusted repository runs untrusted until the
folder has its own entry.

An untrusted session:

- loads its thread `read-only` with `on-request`, and sends every turn with the `readOnly`
  sandbox and `on-request`, in every mode;
- refuses to start in `bypass`, and starts as `rules` when asked for `acceptEdits`;
- throws `refused("Codex does not trust this folder")` for `apply(.mode(.bypass))` and
  `apply(.mode(.acceptEdits))`;
- offers only `rules` and `plan` in its catalog.

### Turns

- `send` writes `turn/start` when no turn runs, and `turn/steer` with the running turn's id
  when one does. The receipt is `startedTurn` or `injected`. A steer that app-server answers
  with `-32600` and "no active turn" is sent once more as a `turn/start` with the same
  input and client id.
- Every `turn/start` carries the policy of the mode as it is now and of the folder's trust,
  the model and the effort. The model is the spec's, else the thread's; without one the
  message is refused. The effort is the spec's, else the thread's `reasoningEffort`.
- The turn's id is noted when the answer to `turn/start` is read, in line order. A message
  sent before `turn/started` arrives therefore steers that turn.
- Messages and interrupts are sent one at a time, in the order they were given. At most 64
  wait; one more is refused.
- A message is at most 1 MiB of text and 64 mentions. An image mention becomes a
  `localImage` under the working directory: its path must be relative, without `.`, `..`
  or empty parts and without hidden characters. The path is not resolved; the engine checks
  what a mention points at. Other mentions ride in the text only; the first time that
  happens the session emits `notice(.warning("codex-mentions-sent-as-text"))`.
- `interrupt` writes `turn/interrupt` for the running turn, and does nothing when none runs.
- `apply` changes the mode, the model or the effort for the next turn. A model or effort
  must pass `LaunchRecord.isSafeOption`.
- `turnEnded.startedByAgent` is false only for a turn that follows a `turn/start` the
  session wrote and app-server accepted.
- `cancelInput`, `perform`, `searchFiles`, `history`, a queued message and
  `thinkingTokens` throw `unsupported`.

### Answers

`answer(_:with:)` writes the result of a request that is open, once. Any other id throws
`refused("unknown request")` and writes nothing. The result is built from the request the
mapper holds, not from the event that was shown, and an answer that does not fit leaves the
request open.

| Request | Answer | Result |
|---|---|---|
| command | `.deny` | `{"decision":"decline"}` |
| command | `.allow(.once)` | `{"decision":"accept"}`; needs `readable`, and `accept` among `availableDecisions` when Codex lists them |
| command | `.allow(.session)` | `{"decision":"acceptForSession"}`; also needs `acceptForSession` listed |
| patch | `.deny` / `.allow(.once)` | `decline` / `accept`; the allow needs `readable` and a patch of this thread's running turn. Never for the session |
| permissions | `.deny` / `.allow(.once)` | `{"permissions":{},"scope":"turn"}` / the profile as asked, without its null members, for the turn. Never for the session |
| questions | `.answers` | `{"answers":{<question id>:{"answers":[…]}}}`: the labels picked, as Codex sent them, then the typed text |
| questions | `.deny`, `.skipQuestion` | `{"answers":{}}` |
| form or page | `.form(accepted: true, values)` | `{"action":"accept","content":…,"_meta":null}`; the values must pass `FormSchema.validated`, and the form must carry the whole message (`FormSchema.carries`). A page has no content |
| MCP tool approval | `.allow(.once)` | `{"action":"accept","content":null,"_meta":null}`; needs `readable` |
| any elicitation | `.deny`, `.form(accepted: false)` | `{"action":"decline","content":null,"_meta":null}` |

- Any other pairing, and an allow with `switchMode`, throws `refused`. `cancel` is never
  sent: a decline keeps the turn. No result can carry an amendment decision.
- Answers to questions are checked with `QuestionPrompt.validated`. Typed text is taken
  only where the question has `isOther` or no options. A secret's text is sent as typed; it
  is not cleaned, stored or logged. Two questions under one id cannot be answered, only
  skipped.
- If the write fails, the request is put back and emitted again as `approval`, so it can be
  answered again. `approvalCancelled` is emitted instead when Codex closed the request
  meanwhile (`serverRequest/resolved`), when its turn ended, or when 64 requests are open
  already; in that last case Codex also gets a decline for it. Nothing is emitted when the
  process ended (its end withdrew everything) or when Codex sent the same id again
  meanwhile (the new request stands).
- The mapper's refusals (`takeReplies`) are written from a task of their own, oldest first,
  so a slow write never stops the reading. A write that fails while the process lives is
  tried again after a pause (one second with the default timeouts), without waiting for
  another line. A refusal the transport can never carry is dropped and counted in the log
  (`refusal-dropped`). At most 256 wait: one more ends the session as unresponsive.

### Requests, deadlines and the end

- Every request of Octopod's has a deadline of `requestTimeout` (30 s by default) on the
  injected clock. A watchdog checks the deadlines at least every 100 ms while a request is
  open. A timeout throws `timedOut(<method>)` for that call and never ends the session. An
  answer that arrives later is counted and dropped. At most 64 requests are open at once.
- A JSON-RPC error throws `refused("rpc error <code>")`. Its message is never logged or
  passed on.
- Every write is bounded in real time by `writeTimeout` (10 s by default), through
  `BoundedWork.run(within:)`. A write that fails throws `notRunning`, or
  `refused("line too long")` for a line the transport cannot carry. The first write that
  does not return in time marks the input as stuck: the session emits
  `notice(.warning("unresponsive"))`, fails every waiting call with `timedOut("write")`
  and stops the process. Later writes fail at once with the same error.
- A request's deadline is set, and watched, from before its write.
- Before each line the session waits for room in `AgentEventQueue` (4 096 events). A
  consumer that does not read therefore stops the reading, and the transport's own bounds
  push back on the process.
- `stop()` first lets the reading run free of the consumer (`drain`). Everything is still
  emitted while fewer than 4 096 events wait. Past that, streamed text and rows are left out
  and counted in the log (`dropped-after-stop`); a row that closes a tool call,
  `approvalCancelled`, notices, `turnEnded` and `exited` are always kept. It sends `turn/interrupt` for a running turn
  from a task of its own, and waits at most `stopWait` (5 s by default) for the turn to end,
  on the injected clock and in real time. It then always stops the transport, with a 5 s
  grace. It is safe to call at any time and more than once. A consumer that cancels the
  event stream stops the session the same way, without the interrupt.
- When the process ends, every waiting call throws `notRunning`, the mapper closes the
  turn and withdraws the open requests, and `exited` is the last event. Its stderr tail is
  cleaned by `CodexShown.tail`, and `AgentExit.lost` passes through unchanged. When the
  stream ends without `exited`, the session asks the transport how the process ended
  (`stop(grace: .zero)`) and reports that.
- The log gets counts and Octopod's own words: never a line's text, an error's message, an
  answer or an account detail.

### Restore

A session whose app-server outlived the app is restored from its broker's journal
([session-broker.md](session-broker.md#replay-contract)) instead of shaking hands. The code is
in `CodexSession+Restore.swift`.

`start()` checks the launch spec, starts the transport and then asks it for a replay, when it
is a `ReplayingTransport`. A broker's transport (`DurableTransport`) bounds its own attach,
so the session sets no deadline for it; any other transport has `requestTimeout` of real time
(`timedOut("replay")`). A `stop()` that comes meanwhile fails the start with
`handshakeFailed("process ended")`. A broker that was never reached (no replay, and
`failure()` set) fails it with `launchFailed("broker")`: nothing is written.

- **No replay** (a fresh launch): the handshake above runs.
- **A replay:** `fold` restores the session from it. Nothing is written. Then the refusals
  that are still owed are written (`settle`), and the line pump starts after the last
  record. A replay that holds an exit ends the session, and nothing more is read.

**A start that fails** (`refuseStart`):

- A process this start launched is stopped.
- A `stop()` that comes while the replay is awaited reads the unread stream to its end for
  its `exited` alone (`readToEnd`): nothing was restored, so no other line is shown.
- A process that was already running is let go of (`detach`), not stopped: that this host
  cannot restore it is no reason to end a turn that may be running. This holds for a journal
  without a handshake, another Codex version, another thread, a sandbox the spec no longer
  allows and a bypass the folder's trust does not allow.
- Two failures stop a process that was already running (`mustStop`): `apiKeyInUse`, and
  `refused("sandbox not launched")`, a journaled thread in a sandbox no load of Octopod's
  asks for (`dangerFullAccess`, say). The stream is then read to its end, so the `exited`
  that is emitted is one that was seen.

`restore(from:)` folds a replay into a session that was never started and ends it: for a
journal read from disk, whose process nobody is attached to. With an exit in the journal,
`exited` is the last event. Without one nothing was seen to end: the events end with
`notice(.warning("broker-lost"))`, without `exited`, and nothing is withdrawn
(`letGo(lost: true)`). The transport is never touched. A session that was started or restored before refuses
both with `refused("already started")` and changes nothing.

`fold` runs without a suspension. Records, gaps and drops are sorted by number, and a number
that was already folded is skipped, so a replay delivered twice or out of order restores the
same session. All its events are queued at once: nothing reads them before `start()` returns.

| In the replay | What the fold does |
|---|---|
| an `in` record | the line goes the way a live line goes (`received`), with the record's time |
| an `out` request | its id is taken; its answer is expected (`journaled`). A `turn/start` marks the next turn as the user's. A `turn/start` or `turn/steer` is remembered by its message's id (`resent`) |
| an `out` result or error | the request of app-server's with that id is closed, whatever the answer said. An id that is not open closes nothing |
| any other `out` line | nothing. A line that is not one of Octopod's is counted in the log (`replay-unread`) |
| a gap | nothing is shown, and the handshake is over: `catalog` is emitted before it when it was not yet. See [Turns across a gap](#turns-across-a-gap) |
| a drop | `notice(.oversizedLine(bytes))`, as for a live line that was too long (`dropped`). The earlier host's unanswered requests expire: the line may have been an answer |
| an exit | the session ends: open requests are withdrawn, the turn is closed, `exited` is the last event |

**The handshake** is read from the journal with the checks of a live start, each answer once
and in order:

- `initialize`: the supported Codex minor, or `versionUnsupported`.
- `account/read`, after it: the ChatGPT subscription, or `apiKeyInUse`. No account emits
  `notice(.authRequired)` and fails with `handshakeFailed("not signed in")`.
- `config/read`, the first one answered before the thread's reply: whether Codex records the
  folder as trusted (`CodexTrust.recordsTrust`, so only the user's own layer counts). A later
  `config/read` changes nothing.
- `thread/start` or `thread/resume`, after the first two: `threadLoaded` judges it. The folder
  is trusted only when the launch spec says so **and** the journaled `config/read` recorded
  it. So a journal without a `config/read` reply restores read-only, and a spec that says
  "untrusted" never restores a writable thread: that journal is refused with
  `handshakeFailed("unexpected sandbox")`. Bypass in an untrusted folder is refused, and
  `acceptEdits` there runs as `rules`, as at a live start.
- The thread's sandbox: a live start accepts only the one it asked for. The journal's thread
  was loaded with the mode of that time, so a restore in a trusted folder accepts `readOnly`
  and `workspaceWrite`. A folder that is not trusted accepts `readOnly` alone. Anything else
  is refused. Every turn still carries its own sandbox.
- A spec that resumes a thread must name the journal's thread (`thread mismatch`).
- The four reads after the thread: the first result of each is kept. `catalog`, the limits
  and the warnings are emitted when `skills/list` is answered, with that record's time. When
  that answer is missing, they are emitted at the first gap or before the first request
  that is not part of a start, from the reads that were answered.
- A journal that ends inside the handshake, over a live process: `start()` finishes the
  reads before it returns (`completeReads`). A read an earlier host wrote is waited for,
  one nobody wrote is sent, each is optional, and then `catalog` is emitted with the host's
  time. For a journal alone, or one that holds an exit, `catalog` is emitted at the end of
  the fold from what was answered.

A replay without an accepted `initialize` reply, `account/read` reply and thread reply fails
with `handshakeFailed("journal has no handshake")`. A fold stops nothing itself: `start()`
ends the session as described above.

**Requests of app-server's.** A request with no journaled answer is open after the restore:
it is emitted as the same `approval` the first host showed, once, and waits for `answer`. So a
stored decision still matches it (`ApprovalBroker.answer` compares the record with the
request). A restore never answers one. A request the journal holds an `out` answer for is
closed: `answer` throws `refused("already answered")` for it, and `answeredRequests` lists
it, so an engine can resolve its own record. `openRequests` lists the ones that wait.

A request the mapper refuses to show (an unsupported method, say) is owed a refusal. The
refusal is written after the fold, unless the journal holds an `out` answer for that id. At
most 128 are owed. A request past that gets no answer from this host, and
`notice(.warning("unanswerable-request"))` says so once. It never ends the session.

**Requests of Octopod's.** `RPCCorrelator.reserve(through:)` moves the id counter above the
journal's highest number and above every id an `out` request names. Each request took a
number of the journal, so an id that a gap may hide is not used again. A request whose answer
is not in the journal stays in `journaled` (at most 256; past that the lowest id is
forgotten). When its answer arrives live it is read, not counted as unexpected: a
`turn/start` answer names the turn a message then steers. Such a request expires
(`expireJournaled`) `requestTimeout` after the restore, on the injected clock, and at once
when a line was too long to keep. Whoever waits for it then gets `timedOut(<method>)`.

**A message that is sent again.** The fold keeps the last `turn/start` or `turn/steer` of
each message, by the client's id, with its JSON-RPC id and its answer (`CodexSentMessages`,
the most recent 256). `send` looks there first (`resend`):

| The journal says | `send` |
|---|---|
| nothing of this message | writes it, under the client's id |
| accepted | returns `startedTurn` or `injected`, and writes nothing |
| no answer yet | waits for that answer, then as the other rows |
| a steer that found no turn, and no start after it | writes the start (or a steer, when a turn runs now) under `derivedId("start", …)`, as the live path does |
| refused otherwise | throws `refused("rpc error <code>")`, and writes nothing |
| expired, or lost with the session | throws `timedOut(<method>)` or `notRunning` |

While a journaled `turn/start` has no answer, a failed `turn/start` of another message does
not clear "the next turn is the user's".

**A wider turn.** When the last journaled `turn/start` carried a sandbox or an approval
policy that this session would not send now (a writable sandbox under plan mode, `never`
under a mode that asks), and its turn is not over, the fold emits
`notice(.warning("codex-turn-policy-wider"))`. The turn runs on with what it was given.

**Incomplete history.** `notice(.warning("history-incomplete"))` is emitted once per
session: with the first line that was too long to keep, live or in a replay, or else with an
exit whose `lost` is above 0, before that exit's events. A gap does not raise it: a
checkpoint and the ring of streamed pieces drop only what the complete lines repeat or what
history holds.

#### Turns across a gap

A journal is cut at whole segments, so what is kept after a gap can begin inside a turn, and
a turn that ran before the gap may have ended inside it. After a gap, the first line of this
session's thread about an item (`item/…`) or a turn's end settles which turn runs
(`reconcileTurn`):

- It names another turn than the one the mapper holds: that turn ended in the gap. It is
  closed as interrupted, which fails its running tool calls and withdraws its open requests
  (`approvalCancelled`).
- No turn runs and the line is about an item: that turn runs. `turnStarted` is emitted for
  it. Nobody knows who started it, so its end says `startedByAgent: true`.
- `turn/started` needs none of this: the mapper ends the turn before it by itself.

A gap does not take a turn from the user. A journal is not cut by a checkpoint while a
`turn/start` waits for its answer or its turn, so a gap there is the ring's. Only when the
turn a `turn/start` was answered with is not the one the settling line names is that turn
over: the one that runs then counts as the agent's.

### Under a broker

When the transport is a `DurableTransport` (`BrokerTransport`), the process outlives the
host. The code is in `CodexSession+Durable.swift`. `CodexSession` conforms to
`DurableSession` (`detach()`, `checkpoint()`, `brokerFailure()`), the protocol the engine
reaches both drivers through (`Sources/MCHost/Drive/DurableSession.swift`).

**Write ids.** Every line goes out through `write(_:id:)`, never without an id. The broker
applies an id once, so a line that is written again is not doubled.

| Line | Its id |
|---|---|
| a message (`turn/start`, or `turn/steer` into a running turn) | the message's `clientId` |
| the `turn/start` that follows a steer that found no turn | `derivedId("start", <clientId>, "")` |
| any other request of Octopod's | `derivedId("request", <JSON-RPC id>, "")`. A restore never reuses a JSON-RPC id |
| an answer or a refusal | `derivedId("answer", <request id>, <SHA-256 of the request's line>)`. Every host that read the line, live or from the journal, makes the same id; a later request under the same JSON-RPC id is another line, so its answer is another write |
| `initialized` | `derivedId("notification", "initialized", "")` |

`derivedId` is a version-5-shaped UUID from a SHA-256 of its parts.

**Deadlines.** The transport reconnects and waits out a busy broker, so the session sets no
write deadline over it. `ETIMEDOUT` is written again under the same id, three times in all,
then the call fails with `timedOut("write")`; the session goes on and the process is not
stopped. Other failures are mapped by `failure(ofWrite:)` (`refused("journal full")`,
`refused("disk full")`, `notRunning`, …). A request's own deadline (`requestTimeout`) runs
from when its line was written.

**An answer that may have landed.** When the write of an answer fails with
`timedOut("write")` or `notRunning`, the line may still reach the process. The request is
shown again, and takes only the same answer: it goes out under the same id. Another answer
throws `refused("answer pending")`. A refused write reached nothing, so any answer fits
again. A `turn/start` whose write may have landed keeps the next turn the user's.

**Refusals.** A request that got its refusal counts as answered (`answeredRequests`, and
`already answered` for an `answer`). A refusal the transport can never carry is dropped, and
`notice(.warning("unanswerable-request"))` says that the request gets no answer. More than
256 refusals waiting to be written mean the process takes no input: the session emits
`notice(.warning("unresponsive"))` and lets go (`detach`). It does not stop a process under
a broker for that.

**Letting go.** `detach()` ends the session and leaves the process running: the events end
without `exited`, waiting calls fail with `notRunning`, and nothing is interrupted, answered
or withdrawn. A consumer that cancels the event stream detaches too. For a process of the
host's own, `detach()` is `stop()`.

**The end of the stream.**

| What the transport says | What the session does |
|---|---|
| `exited` | the process ended: `ended`, as ever |
| `exited` with the bare crash (`lostExit`) while `failure()` is `.gone` | the broker recorded no exit. `letGo(lost: true)`: `notice(.warning("broker-lost"))`, nothing withdrawn, no `exited` |
| the stream ends without `exited`, `failure()` nil | the host let go: the events end, nothing is said |
| the stream ends without `exited`, `failure()` set | `broker-lost`, no `exited` |

`stop()` returns an exit in every case, because it must. Under a broker that value is no
proof: only `exited` among the events is. `brokerFailure()` passes the transport's
`failure()` on.

**The pin.** After a launch the session pins the journal through the transport's position
once `catalog` is out, the last event of a start. After a restore it pins through the record
at which the fold found the handshake to end (`pinSeq`): the answer to `skills/list`, or the
record before the first request of a started session, or the journal's last record.

**Cutting the journal.** After every live line the session notes the transport's position.
When it is at rest (`mayCheckpoint`: no turn running or asked for, no request open or being
answered, no refusal owed or waiting, no request of Octopod's or of an earlier host without
an answer), that position is a rest point. A fold that ends at rest notes one too.
`checkpoint()` cuts at the last rest point and returns true. It returns false when there is
no broker, nothing new to cut, the session does not run, something written has no answer
yet, or the consumer has not taken every event emitted up to the rest point: a crash would
then lose those events for good.

**A full journal.** The session reads the transport's `degradation`. While it says
`journalFull`, the journal is cut at once, again after every line that is read, and again
when a request got its answer or its refusal was written (`floorMoved`). The cut is at a new
rest point when there is one, else at the last line the session handled (`handledSeq`):
never at a line the transport has read ahead and the session has not seen. It is never at or
past the record of the oldest request of app-server's that has no answer in the journal: one
that is open, one being answered, and one whose refusal is owed or waits to be written
(`openSeqs`). A restore needs that line to show or refuse the request. A cut that is not at
a rest point goes through a turn; `notice(.warning("journal-cut"))` says so once.

**Lines the live stream skips.** The session reads the transport's `gaps`. A gap the fold
already covered is ignored. Any other one is counted in the log (`gap`) and nothing is said:
only streamed pieces are skipped, each piece names its item, and the complete item that
follows replaces what the pieces built.

### The broker's side

`CodexLaunch+Broker.swift` holds what the engine tells a session's broker.

- `CodexLaunch.ephemeralPrefixes`: `{"method":"item/agentMessage/delta"`,
  `{"method":"item/commandExecution/outputDelta"`, `{"method":"item/plan/delta"` and
  `{"method":"item/reasoning/`. A line that starts with one is a streamed piece: the
  `item/completed` that follows repeats it, and the mapper reads no reasoning notification.
- `CodexLaunch.isCheckpoint(_:openApprovals:)`: true for `turnEnded` when no request is open.
- `CodexLaunch.endsHandshake(_:)`: true for `catalog`. The handshake to pin ends there, not
  at `ready`: the four reads are answered after `ready`, and a restore builds the catalog
  from them. A journal pinned at `ready` restores with an empty catalog once it is cut.

## Tests

`Tests/MCHostTests/Codex/`: `JSONRPCTests`, `CodexWireTests`, `CodexServerRequestTests`,
`CodexMethodTests`, `CodexLaunchTests` and `CodexVersionGateTests` for the wire layer;
`CodexEventMapperTests`, `CodexItemMappingTests`, `CodexRequestMappingTests`,
`CodexHostileOutputTests`, `CodexUsageTests` and `CodexShownTests` for the mapper. The lines they read are in
`Tests/MCHostTests/Fixtures/agentscript/codex/` (`lines-turn`, `lines-approvals` and
`lines-malformed`), loaded by `CodexFixtures.swift`. The lines are hand-built from the 0.172
schema and the research note, not recorded from a live run.

The session driver's suites are `CodexSessionStartTests`, `CodexSessionTurnTests`,
`CodexSessionApprovalTests` and `CodexSessionLifecycleTests`, with `CodexTrustTests` and
`RPCCorrelatorTests`. `CodexSessionHarness.swift` holds what they
share: a clock moved by hand, a transport that can refuse a write, and a transport driven
by hand. They replay the `.agentscript` fixtures of the same folder through
`ScriptedTransport`. A whole start is `handshake` (untrusted) or `handshake-trusted`,
followed by `handshake-reads`; `turn`, `steer`, `steer-idle`, `approval-accept`,
`approval-decline`, `user-input`, `elicitation`, `interrupt`, `crash` and `untrusted` each
continue from there, and `api-key` and `wrong-version` are starts that fail. Only
`handshake` is a recording; the others are written by hand from the 0.172 schema. No test
runs `codex` or reads `~/.codex`.

A session under a broker is tested by `CodexDurableTests`, over `CodexDurableDouble`
(`CodexDurableHarness.swift`), and by `CodexDurableRoundTripTests`: a `CodexSession` over a
real `BrokerTransport` and broker on a temporary data root (`RoundTrip`), with a `/bin/sh`
process that answers as app-server does, through two restarts of the host.

Restore is tested by `CodexRestoreTests`, `CodexRestoreEdgeTests` and
`CodexRestoreJournalTests`, with `CodexRestoreHarness.swift`. The journals are `journal-idle` (a folder Codex does not trust),
`journal-mid-turn`, `journal-open-approval`, `journal-answered-approval` and `journal-exited`
(a trusted folder), in the same fixtures folder, in the journal's on-disk format.
`theJournalFixturesAreWhatALiveSessionJournals` makes each one again from the scripts above
through a transport that journals (`CodexJournalingTransport`) and compares the lines.
`theRestoredStateIsTheLiveOne` feeds each journal to a live session, line by line, and
requires the same events as the restore gives.
`aJournalThatWasPinnedCutAndLostItsStreamedPiecesRestores` restores from a journal that a
real `Journal` wrote to a temp folder with `CodexLaunch.ephemeralPrefixes`, pinned, cut after
each turn and read back by `JournalReader`.

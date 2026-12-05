# Codex app-server: the wire subset

> This area is being rebuilt (structured sessions, spec
> `docs/superpowers/specs/2026-11-29-structured-sessions-design.md` §4.3, §7.2, §7.3). Today the
> code holds the wire layer, the event mapper, the session driver (`CodexSession`) with its
> commands, catalog, history and queue, and the sign-in (`CodexLogin`). The engine does not
> start a session through them yet.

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
| `CodexPolicy.swift` | `CodexPolicy`: the policy app-server runs with, as the host stores it |
| `CodexSession+Resend.swift` | messages an earlier host wrote (`CodexSentMessages`), and its requests that have no answer yet |
| `CodexSession+Handshake.swift` | the handshake and the folder-trust check |
| `CodexSession+Turns.swift` | messages, steers, interrupts, settings, and the request plumbing with its deadlines |
| `CodexSession+Input.swift` | a message as input parts (`/init`, skills, mentions) and the thread's queue |
| `CodexAttachments.swift` | `CodexAttachments`: the check of the files a message names, and `CodexFiles` |
| `CodexCommands.swift` | `perform`, `searchFiles`, and the lists the session keeps current |
| `CodexReplies.swift` | `CodexReplies`: app-server's answers to those commands, read as untrusted |
| `CodexCatalog.swift` | `CodexCatalog`: the session's catalog from `model/list`, `collaborationMode/list` and `skills/list` |
| `CodexParity.swift` | `CodexParity`: spec §9.2 as data, the presence rule and Codex's `/init` prompt |
| `CodexHistory.swift` | `history()`: `thread/turns/list`, page by page |
| `CodexLogin.swift` | `CodexLogin`: the ChatGPT sign-in on a short-lived app-server |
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
`CodexVersionGate.supported` together. Then check `CodexParity` and its `/init` prompt
against the new version's command list, and update spec §9.2 with any difference. Do not
read the installed binary for it: it lives under `~/.codex`. The check is a step of the
live verification (Z1).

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
| `servers` | the MCP servers as last published, for the catalog and `mcpList` |

### Threads and turns

- `threadOpened` returns nothing unless the thread id is a UUID (36 characters), which is how
  Codex names a thread. The id later reaches `codex resume` and file paths. The model and the
  CLI version are kept only when they pass `LaunchRecord.isSafeOption`.
- Once the thread is known, a notification that names another thread (a subagent's) is
  skipped, except `thread/tokenUsage/updated` for the first thread a `spawnAgent` call names
  in its `receiverThreadIds`: that call's row is shown again with `tokens`, the thread's
  `tokenUsage.total.totalTokens`, at the time the call started, in the state the call is in
  now. A spawn closed as failed (its turn or the process ended) keeps that state in its
  record (`spawnClosed`), so a late report never shows it running again
  (`Sources/MCHost/Agents/Codex/AppServer/CodexEventMapper+Subagents.swift`). The mapper
  keeps at most `maxSpawnedAgents` (64) such threads (`CodexSpawn`); a spawn reported again
  keeps its count. A count that is not a whole number from 0 to `TokenCount.max` is none. A server request is shown whatever thread it names, because nothing else would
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
| `commandExecution` | tool `Shell`: the command inside the shell wrapper, the end of its output (4 KiB), and `summaryIsWhole` (`CommandSummary.isWhole`: one line, no `$'`, the same bytes as the summary). The rollout parser (`CodexItemMapper`) sets it too, never for an argument list it joined with spaces |
| `fileChange` | tool `Patch`, one row per item: the file or the number of files, the diffs, lines added and removed |
| `mcpToolCall` | tool `mcp__<server>__<tool>` |
| `webSearch`, `imageView` | tools `WebSearch`, `ViewImage` |
| `collabAgentToolCall` | tool `Agent` for `spawnAgent` (it starts a subagent), `Agents` for every other collab tool (`wait`, `sendInput`, `closeAgent`…) |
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
- MCP servers are a level: the whole set (at most 128), emitted only when it changed. A
  server is kept only under a name that is shown exactly as it came
  (`CodexEventMapper.isServerName`: not empty, at most 128 characters, one line, nothing
  hidden). A name that cleaning would change is dropped, not cleaned: cleaned, it could
  read as another server's.
- `serversListed(_:partial:)` replaces the set. With `partial` (Codex has more pages) the
  servers known before and not listed are kept.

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
- The catalog is built by `CodexCatalog.make` (see [Catalog and parity](#catalog-and-parity)).
- A `skills/changed` notice that arrives during the handshake is remembered, and the skills
  are read again right after it.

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

### Asking Codex to record trust

**Trust this folder in Codex** in New session (CDX1) is the one place Octopod makes Codex
record trust, and only after the user's click. Octopod still never writes the file: Codex
does, as it does when a terminal user answers its trust question. `CodexTrustProbe`
(`Sources/MCHost/Agents/Codex/AppServer/CodexTrustProbe.swift`) runs on a short-lived
`codex app-server` started by `HostEngine+FolderTrust.swift`:

- `read(transport:cwd:)`: `initialize` (the supported minor), `initialized`,
  `config/read {cwd, includeLayers: true}`, judged by `CodexTrust.recordsTrust`. Nothing is
  written.
- `record(transport:cwd:)`: the same greeting, `account/read` (the ChatGPT subscription, or
  `notSubscription`), `config/read`; a folder already trusted is left alone. Otherwise one
  `thread/start {cwd, sandbox: "workspace-write", approvalPolicy: "on-request",
  config: {"features.hooks": false}}`: Codex writes `[projects."<folder>"] trust_level =
  "trusted"` while it loads that thread (probes.md, case (b)). No `turn/start` is sent, and a
  thread with no turns is never saved (probes.md, "Zero-turn thread"), so nothing shows in
  the Resume list. A last `config/read` says whether Codex recorded it.

`record` reads the merged `projects` table before the thread load and after it, and returns
every other key whose entry appeared or changed (`TrustRecording.otherFolders`, at most 8,
cleaned); the host reports them in the answer's `failure`. The thread load makes Codex load
the folder's own settings, so MCP servers in the user's or the project's
`.codex/config.toml` may start for it. The repository has no evidence that a per-thread
`config` override of `mcp_servers` is accepted, so none is sent; live check 2.18 records
what starts. The host asks only for a folder that is its own real path and either outside
Git or its repository's top level (`HostEngine.recordingRefusal`).

The repository's schema notes list no direct config-write request that Octopod may use:
`config/value/write` and `config/batchWrite` write the user's global Codex state and are
banned (`CodexMethodTests`, spec §9), so the thread load is the Codex-owned way. A folder
that is not a plain absolute path that shows as it is (`CodexTrustProbe.isAskable`) is never
sent. Lines and time are bounded as for the usage probe (`UsageProbeRun`, `UsageProbeLines`,
30 s), and the process is stopped at the end whatever happened.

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
- A message is at most 1 MiB of text and 64 mentions (see [Messages](#messages) for what
  its text and mentions become).
- `interrupt` writes `turn/interrupt` for the running turn, and does nothing when none runs.
- `apply` changes the mode, the model or the effort for the next turn. A model or effort
  must pass `LaunchRecord.isSafeOption`.
- `turnEnded.startedByAgent` is false only for a turn that follows a `turn/start` the
  session wrote and app-server accepted.
- `thinkingTokens` throws `unsupported`, and so does a fork at launch.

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
- **A replay:** `fold` restores the session from it. Nothing is written while it folds:
  no handshake, no message and no answer. The line pump starts after the last record. A
  replay that holds an exit ends the session, and nothing more is read.

**What a restore may send**, after the fold and over a live process only:

| Line | When |
|---|---|
| a refusal | for a request nobody was shown and the journal holds no answer to (`settle`) |
| `account/rateLimits/read`, `model/list`, `collaborationMode/list`, `skills/list` | the journal ends inside the handshake (`completeReads`) |
| `thread/backgroundTerminals/list`, `mcpServerStatus/list`, `skills/list` | the journal says the list changed (`followWhatChanged`), as after a live handshake |
| `thread/queue/delete` | a message waits in the queue under another policy than the spec's (`holdToPolicy`) |
| `turn/interrupt` | a turn the session did not start runs under another policy than the spec's (`holdToPolicy`) |

It never sends an allow, a message or a second handshake.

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
  reads before it returns (`completeReads`). Every read without a journaled answer is sent
  now, also one an earlier host wrote: its answer may never come. Each has the request
  deadline and is optional; after one that times out the rest are not sent. Then `catalog`
  is emitted with the host's time. For a journal alone, or one that holds an exit, `catalog` is emitted at the end of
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

**A message that is sent again.** The session keeps the last `turn/start`, `turn/steer` or
`thread/queue/add` of each message, by the client's id, with its JSON-RPC id, its write id
and its answer (`CodexSentMessages`, the most recent 256). The fold fills it from the
journal, and every live send adds to it. `send` looks there first (`resend`):

| The journal says | `send` |
|---|---|
| nothing of this message | writes it: a steer or a queue add under the client's id, a start under its start id |
| accepted | returns `startedTurn`, `injected` or `queued`, and writes nothing |
| no answer yet | waits for that answer, then as the other rows |
| a steer that found no turn, and no start after it | writes the start under its start id; when a turn runs now, a steer under an id of its own. This also holds after a start that the broker refused to write: the steer's refusal stands again |
| refused otherwise | throws `refused("rpc error <code>")`, and writes nothing |
| no answer, and none is waited for any more (it expired, or a live write may have landed) | writes the same line again, under the JSON-RPC id and the write id it had (`Resend.retry`). A broker that has the first one drops this one, so nothing is doubled; the answer to that id is then waited for as ever |

A wait that ends without an answer throws `timedOut(<method>)`, or `notRunning` when the
session ended. A live write that reached nothing (a refusal of the broker's) is forgotten:
the next send is a new line.

An answer that arrives after its request timed out or expired is still read for what became
of the message (`messageAnswered`): the next send of it then writes nothing.

**The policy Codex runs with.** `appliedPolicy` is what app-server was last told to run with.
It is set when a line is read, in line order: by the thread's reply, and by every accepted
`turn/start`, to the policy that line carried (`CodexSentMessage.policy`). When a start was
written again under the same ids with another policy (`Resend.retry` after a mode change),
which line Codex took is not known, and the policy is nil. Every change is emitted as
`AgentEvent.policy(CodexPolicy?)`, except while a journal is folded: a fold emits only the
policy it ends with, once, after the last record's events, so a host that dies during a
replay cannot have stored one the journal merely passed through. `CodexPolicy` (`CodexPolicy.swift`) is the approval policy,
the sandbox and the collaboration mode as the wire names them, and is `Codable`. The host
stores the last one and hands it back in `AgentLaunchSpec.lastAppliedPolicy`.

**The policy across a restore.** In a fold `appliedPolicy` is never taken from the spec's
mode. It is, in this order:

1. what the journal says: the journaled thread load, then each accepted journaled
   `turn/start` (`loadPolicy`, `turnPolicy`). A line whose policy is not one Octopod sends
   makes it unknown (nil);
2. across a gap, the same policy when the same turn runs after it;
3. when a gap left it unknown and no later line said it: `spec.lastAppliedPolicy`, the
   host's own record. A record that is not one Octopod sends reads as none;
4. otherwise nil.

So an idle session restored from a journal that was cut allows a review when the host hands
its record back, and refuses it without one. While it is unknown or differs from the
spec's, the guards of [Turns under an old policy](#turns-under-an-old-policy) hold: a queue
add and a review are refused, and a turn the session did not start is interrupted. The fold
itself interrupts and takes back nothing; `holdToPolicy` does that once, after it.

**The queue across a restore.** A journaled `thread/queue/add` with its answer is a message
that waits in the queue again (`inputState(.queued)`, and Codex's id for the entry), so
`cancelInput` and the take-back on a mode change work. A journaled `thread/queue/delete`
that deleted drops it. A message Codex took from the queue starts the user's turn, as live.
An add without its answer is finished by the answer when it comes live.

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
| a message steered into a running turn (`turn/steer`), or queued (`thread/queue/add`) | the message's `clientId` |
| a message's `turn/start`, always | `derivedId("start", <clientId>, "")`. A steer and a start of one message never share a write id, so the broker never takes the second for the first |
| a steer of a message whose earlier steer found no turn | the id made from its own JSON-RPC id, as any other request |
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
## Catalog and parity

### `CodexParity`

app-server does not publish the TUI's built-in slash commands and reads no slash command in
a message. `CodexParity` (`CodexParity.swift`) is therefore Octopod's own list, spec §9.2 as
data. Every string in it is Octopod's; nothing is read from the agent.

| Member | What it holds |
|---|---|
| `commands` | the palette's rows, each an `AgentCommandInfo` with source `builtin` |
| `elsewhere` | built-ins whose function Octopod has without a row: `copy` (the conversation) and `pwd` (Session info) |
| `hidden` | never shown: TUI drawing, keys and voice (`theme`, `statusline`, `title`, `keymap`, `vim`, `raw`, `realtime`, `voice`, `pet`), commands gone in 0.172 (`personality`, `undo`) and Codex's own debugging |
| `names` | every name of the three tables; `overlaps` is empty |
| `needsPresence(_:)` | whether a laptop must prove presence for a command |
| `paletteOnly(_:)` | what `send` answers a typed built-in |
| `initPrompt` | Codex's own `/init` text, copied from the 0.172.0 binary |

A row's route is one of four:

- `native`: `review`, `compact`, `new` and `clear` (`newConversation`), `fork`, `status`,
  `usage`, `mcp`, `clean` and `stop` (`cleanBackground`), `goal`, `memories`, `hooks`,
  `export`.
- `ui`: `model` and `fast` (the model menu), `approvals`, `permissions` and `plan` (the mode
  chip), `resume`, `rename`, `skills` (the palette), `quit` and `exit`, `diff` (`review`:
  the Review sheet), `mention` (`mention`: the `@` picker) and `ps` (`background`: the
  session's background work). The last three surfaces are cases this task added to
  `AgentCommandInfo.Surface` (`Sources/MCProtocol/AgentCatalog.swift`).
- `passthrough`: only `init`. The driver sends `initPrompt` for it. It is the one row
  marked `changesUserConfig`, because it writes the project's `AGENTS.md`.
- `terminal(reason:)`: everything only the TUI can do or that writes Codex's own
  configuration or storage, such as `logout`, `feedback`, `apps`, `plugins`, `agent`,
  `side`, `experimental`, `settings`, `import`, `archive`, `delete`, `worktree`, `cd`.

`needsPresence` is an exhaustive switch over `SessionCommand`: a new command does not
compile until it is decided. It is true for `rewindConversation`, `rewindFiles` (not a dry
run), `fork`, `addDirectory`, `reloadPlugins`, `reloadSkills`, `mcpReconnect`, `mcpToggle`,
`mcpLogin`, `memoryMode` and `unknown`. The proof travels with `ClientMessage.runCommand`;
the engine checks it before it calls `perform`. The driver does not check it.

When the supported Codex version changes, the table is compared with the new version's
command list again (see [Upgrading Codex](#upgrading-codex)).

### `CodexCatalog`

`CodexCatalog.make(sessionId:models:modes:skills:mcp:folderTrusted:)` builds the
`SessionCatalog` from app-server's three lists. At the start, a list that could not be read
(`.null`) is an empty one.

- **Models:** visible ones whose id passes `LaunchRecord.isSafeOption`, each once, with
  their safe efforts (at most 16). The label is cleaned; an empty one is the id.
- **Modes:** `rules`; `acceptEdits` and `bypass` only in a trusted folder; `plan` only when
  `collaborationMode/list` names it.
- **Commands:** `CodexParity.commands`, then one row per enabled skill (source `skill`,
  route `passthrough`), at most 512 skills.
- **Skills:** a skill is listed only when its name is a plain identifier, the rule the
  Claude catalog uses: 1 to 128 bytes of `[A-Za-z0-9._:-]`, starting with a letter or a
  digit. A name of `CodexParity.names` is not listed either, so a skill never stands where
  a built-in is expected. Its file is kept only as a clean absolute path without `.` or
  `..` parts. `CodexCatalog.skills` returns nil for an answer that holds no list.
- **MCP servers:** as the mapper has them, each once, at most 128, without any whose name
  is not shown as it came.

The catalog only describes. No command runs because a row exists: a command runs when the
host calls `perform` with its `SessionCommand`, and a skill is used when the user's message
names it.

The session publishes the catalog at the end of the handshake. It reads `skills/list`
again and publishes the catalog again, when it changed, on `skills/changed` and on
`perform(.reloadSkills)`.

## Messages

`CodexSession+Input.swift` turns an `AgentInput` into `UserInput` parts. `send` first
checks what needs no file and no waiting (`admit`), then takes its turn behind other
messages, then checks the files and builds the parts.

- A message whose text is exactly `/init` (spaces aside) is sent as `CodexParity.initPrompt`.
- A message that begins with `/<name>`, where `<name>` is a skill Codex listed, is sent with
  `$<name>` in place of `/<name>` and with a `skill` part that carries the skill's file.
  Only the first 129 characters after the slash are read for the name.
- A message that begins with `/<name>`, where `<name>` is in `CodexParity.names`, is
  refused before anything is written, with `refused("Use the command palette for /<name>")`.
  app-server reads no slash command, so the text would only reach the model; and a command
  typed as text would go round the presence check. The name is compared as typed: since
  app-server runs no typed command in any case, `/MCP` only reaches the model as text, which
  runs nothing (live check 2.12 records what Codex does). `/init` followed by anything is refused
  the same way.
- Any other text is sent as typed.
- A skill mention is a `skill` part when Codex listed the skill with a usable file. The
  file is always the one Codex gave, never one the client sent. A skill is carried once.
- An agent, an app, or a skill without a listed file rides in the text only. The first
  time that happens the session emits `notice(.warning("codex-mentions-sent-as-text"))`.

### Files a message names

An image mention is a `localImage` and a file mention a `mention`. Codex opens the path
itself, so the path is checked first (`CodexAttachments.paths`):

- The path must be relative, without `.`, `..` or empty parts, without `~` at the start
  and without hidden characters (`refused("mention path")`, before any disk access). A file
  mention's name must be shown as it came (`refused("mention name")`).
- The file is opened under the folder's real path with `O_NOFOLLOW_ANY`: no symlink is
  followed anywhere on the way. An image must be a regular file of at most 20 MiB
  (`refused("image too large")`). A file mention must be a regular file or a folder.
  Anything else is `refused("mention unreadable")`.
- One mention that fails refuses the whole message.
- The path sent is the one that was opened: the folder's real path and the relative path.
- The check runs off the session's executor through `BoundedWork` and is given
  `writeTimeout` of real time. A check that takes longer refuses the message. The session
  holds the check as a `CodexFiles` value, so tests put their own in.

**What is left.** The check and Codex's own open are two opens. A file that is replaced by
a symlink between them is not caught here; then only Codex's sandbox bounds what it reads.

### The queue

- A message with `queueForNextTurn` goes to `thread/queue/add` while a turn runs: the
  receipt is `queued` and `inputState(queued)` is emitted. With no turn running it starts
  a turn like any message.
- A queue entry carries no policy: the turn it starts runs with the one Codex last got.
  - While the mode's policy differs from that one, a queue add is refused with
    `refused("Mode changed: wait for this turn to end, then send")`.
  - When `apply(.mode)` changes the policy while messages wait in the queue, each is taken
    back with `thread/queue/delete` and reported with `inputState(dropped)`, so the client
    can offer to send it again. An add that was on its way is taken back when Codex
    confirms it. A mode with the same policy (`rules`, `acceptEdits`) leaves the queue alone.
  - `apply(.mode)` therefore may wait: one `thread/queue/delete` per waiting message, each
    with the session's request deadline.
  - An entry Codex does not confirm as deleted is kept and counted
    (`queue-not-taken-back`). Its turn is stopped when it starts (see
    [Turns under an old policy](#turns-under-an-old-policy)).
- The answer to `thread/queue/add` is noted when its line is read (`queueAnswered`), in
  line order, like the answer to `turn/start`: `inputState(queued)` therefore never comes
  after the `delivered` of the same message. An answer that names a message the session is
  not queueing is counted (`queue-answer-unmatched`) and changes nothing.
- The session keeps Codex's id of each entry it added, by the client's message id, for at
  most 256 entries; one more queued message is refused. The entry is forgotten when the
  message is reported as delivered, and the turn that delivery belongs to is the user's
  (`startedByAgent` false).
- An entry that is never reported as delivered is forgotten when the turns that could have
  taken it have ended: one more than the number of entries ahead of it, plus the turn it
  would have started.
- `cancelInput` deletes the entry with `thread/queue/delete` and emits
  `inputState(dropped)`. For a message that is not in the queue it throws
  `unsupported("cancel input")`: a steer is part of its turn at once and cannot be taken
  back. When Codex answers that nothing was deleted, it throws `refused("not queued")` and
  nothing is reported as dropped.

## Commands

`perform` (`CodexCommands.swift`) runs one `SessionCommand`. Every argument is checked
before it reaches the wire, and every answer is read by `CodexReplies`.

| Command | Request | Answer |
|---|---|---|
| `compact` | `thread/compact/start` | `done`; a text when instructions were given, which Codex does not take |
| `newConversation` | `thread/backgroundTerminals/clean` for the old thread, then `thread/start` with the policy of the mode and the folder's trust | `done`; `ready` names the new thread |
| `review` | `review/start`, inline on the thread | `done`; the review runs as a turn |
| `rewindConversation` | `thread/revert {beforeTurnId}` | the text "The conversation was rewound. Files were not changed." |
| `fork` | `thread/fork {lastTurnId}`, loaded read-only | `forked(conversationId:)` |
| `mcpList` | `mcpServerStatus/list` | `mcp`; also emitted as `mcp` when it changed |
| `mcpReconnect` | `config/mcpServer/reload`, then the list | `mcp`. Codex reloads all servers, not one |
| `mcpLogin` | `mcpServer/oauth/login` | `openURL` |
| `usage` | `account/rateLimits/read` | a table; also emitted as `limits` |
| `status` | `account/read` for the plan type only | a table: conversation, mode, model, effort, folder trust, plan |
| `hooks` | `hooks/list` | a table |
| `memoryFiles` | none | a table of the thread's `instructionSources` |
| `stopTask` | `thread/backgroundTerminals/terminate`, then the list | `done`, or `refused("not running")` |
| `cleanBackground` | `thread/backgroundTerminals/clean`, then the list | `done` |
| `reloadSkills` | `skills/list` | `done`; the catalog again when it changed |
| `goal` | `thread/goal/get` for no text, `clear` for blank text, `set` otherwise | the goal as text, or `done` |
| `memoryMode` | `thread/memoryMode/set` | `done` |
| `queueList`, `queueDelete` | `thread/queue/list`, `thread/queue/delete` | a table; `done` |

`rewindFiles`, `mcpToggle`, `context`, `permissionRules`, `taskOutput`, `reloadPlugins`,
`addDirectory`, `export` and `unknown` throw `unsupported(<name>)` and write nothing. Codex
never rewinds files, and it switches an MCP server off only by writing its configuration.
The engine does `export` itself.

Rules that hold for all of them:

- **An answer that cannot be read is refused.** When an answer lacks the list or object it
  must hold, the reader returns nil and the command throws `refused("unreadable answer")`,
  counted in the log as `unreadable-answer`. It is never shown as an empty result. This
  holds for the servers, hooks, the goal, the queue, usage, the skills, file matches and
  history pages. What the session knew before stays: its servers, terminals and skills
  are not replaced by an answer it could not read.
- **Between turns only.** `compact`, `newConversation`, `review`, `rewindConversation` and
  `fork` wait their place behind a message that is being sent, and throw
  `refused("turn running")` while a turn runs.
- **The policy that runs.** The session remembers the policy of the last thread load or
  `turn/start` (`appliedPolicy`: approval, sandbox, collaboration mode). A thread load
  names no collaboration mode, so after one it is Codex's default: a session started in
  plan mode has told Codex "plan" only after its first message. `review/start` and
  `thread/queue/add` carry none, so Codex runs them with that one. When the mode's policy
  now differs, a review is refused with `refused("mode changed: send a message first")`
  (a message carries the new policy), and the queue is handled as described under
  [The queue](#the-queue) and [Turns under an old policy](#turns-under-an-old-policy).
  `turn/steer` carries none either and is not refused: it joins a
  turn that is already running under its own policy. Modes with the same policy (`rules`, `acceptEdits`) do
  not differ.
- **Whose turn.** The turn a review or a compaction starts is the user's
  (`startedByAgent` false). A refused request starts none. When `thread/compacted` arrives
  for a compaction the user asked for, the session stops waiting for a turn of its own, so
  a compaction that ran without one does not mark the next turn as the user's.
- **A new conversation** first stops the old thread's background terminals, because
  nothing lists or stops them once the session is on another thread; a failure there is
  counted (`background-unclean`) and does not stop the command. The new thread is judged
  like the first (`threadLoaded`). A reply with another sandbox than was asked for ends the
  session. A reply whose thread id cannot be read leaves the session on its thread and
  throws `refused("unreadable thread")`.
- **A fork** must name a thread with a UUID that is not the session's own. It stays loaded
  read-only in this process and is never driven here.
- **Rows and turns.** `fork` and `rewindConversation` take a row's id. The session knows
  the turn of every row it showed or read from history (at most 4 096) and sends that
  turn. An id it has no row for is sent as it is when it has the shape of an id; Codex
  refuses a turn it does not know.
- **Ids** of rows, terminals and queue entries must pass `CodexEventMapper.isItemId`, or
  the command throws `refused("id")`.
- **A review target** is refused unless it is the uncommitted changes, a branch name with
  nothing hidden, no space and no leading `-`, a commit of 7 to 64 hex digits, or
  instructions of at most 16 KiB with some text.
- **A server** for `mcpReconnect` and `mcpLogin` must be one Codex listed, under the name
  it gave: a name that is not shown as it came is `refused("server name")`, one the
  session does not know is `refused("unknown server")`.
- **The servers are read one page.** When Codex names a next page, the servers known
  before and not on the first are kept, and the log counts `mcp-more-pages`.
- **A sign-in address** is handed on only when it is `https`, has a host, carries no user
  or password, has nothing hidden and is at most 2 048 bytes.
- **A goal** is at most 4 KiB.
- **Errors that are passed over are counted** in the log: `reread-failed`,
  `status-unread`, `background-unclean`.

### Turns under an old policy

A turn the session did not start carries no policy of the session's: the agent's own turn,
or one Codex starts from its queue. While the mode's policy differs from the one Codex last
got, such a turn would run under the old one.

- When `turn/started` arrives for a turn the session did not start and the policies differ,
  the session writes `turn/interrupt` at once, from a task of its own
  (`stopIfUnderOldPolicy`), and counts `old-policy-turn-interrupted`.
- Second line: when a queued message is reported as delivered and the policies differ, its
  turn is interrupted then, unless it already was. This covers a mode change between the
  turn's start and the message.
- A turn is interrupted once.
- The user is told with a notice: "Stopped: this message was queued under the previous
  mode" for a queued message, "Stopped: this turn began under the previous mode" otherwise.
  The queued message is in Codex's thread by then, so it is **not** reported as dropped:
  a resend would send it twice.
- A turn the session started is never stopped here: its `turn/start` carries the policy.
- The interrupt follows the turn's start, so the turn has begun under the old policy; the
  interrupt bounds it. Whether Codex has a request that sets a thread's policy without a
  turn is a live check (Z1); with one, the policy could be sent at the mode change instead.

### What `CodexReplies` reads

- **Files** (`fuzzyFileSearch`): at most 64 matches, each once. A match is kept when its
  root is the working directory, its kind is `file` or `directory`, and its path is
  relative and stays under the folder.
- **Tables** have at most 512 rows. A hook's matcher and command are shown with every
  hidden character made visible; its event, source, trust and handler are shown only when
  they are words Octopod knows, else as `unknown`. A hook is never left out because its
  event is new.
- **Background terminals:** at most 64, by process id, each once; the summary is the
  command inside its shell wrapper, as one clean line.
- **The goal:** `goal: null` is "No goal is set."; a `goal` that is missing or has no text
  objective is unreadable.
- **The plan type** is shown only when it passes `LaunchRecord.isSafeOption`.

### File search

`searchFiles` sends `fuzzyFileSearch` with the working directory as its only root. A query
is at most 256 bytes; a query without text returns nothing and asks nothing.

### Lists kept current

The session reads a list again when Codex says it changed (`follow`):

| Trigger | Read | Emits |
|---|---|---|
| `skills/changed` | `skills/list` | `catalog`, when it changed |
| `mcpServer/oauthLogin/completed` | `mcpServerStatus/list` | `mcp`, when it changed |
| the end of a turn that ran a command, or of any turn while terminals are known to run | `thread/backgroundTerminals/list` | `background`, when it changed. Each terminal's `startedAt` is when the session first saw it listed (its clock), kept while it is listed |

One read of a kind runs at a time. A trigger that arrives meanwhile is remembered and runs
one more read after it, however many arrived. A read that fails or cannot be read leaves
what was known as it was and is counted (`reread-failed`). Nothing is read once the session
ended or `stop()` began.

## History

`history()` (`CodexHistory.swift`) pages `thread/turns/list` (ascending, full items) until
`nextCursor` is null. Each turn goes through `CodexEventMapper.history`, so the rows have
the ids the live stream uses.

- The whole read has one deadline: `requestTimeout` of awake time, on the session's
  `awake` clock (`SleepSafeClock`) and on a `SuspendingClock`, so time the Mac sleeps does
  not count. Each page gets what is left of it. Past it the call throws `timedOut("history")`.
- The reading stops after 64 pages. It then returns the rows so far, the log says so, and
  the session emits `notice(.warning("codex-history-cut"))`. It keeps the newest 4 096 rows.
- A page without a list of turns throws `refused("unreadable answer")`.
- A cursor must be a string of 1 to 1 024 bytes that was not used before; anything else
  ends the reading.
- The turn that runs now is left out. Its rows are streamed; read as history they would be
  closed and what the turn says next would be dropped.
- The session learns the turn of every row, for a fork or a rewind at that row.

## Sign-in

`CodexLogin.start(transport:clock:requestTimeout:loginTimeout:log:)` signs in with the
ChatGPT subscription on an app-server that loads no thread. It writes `initialize`,
`initialized` and `account/login/start` (always type `chatgpt`), and returns the address to
open and a `completed` function.

- The start fails, and the process is stopped, when the Codex minor is not `0.172`, when
  the reply is not a `chatgpt` login with a login id, or when its address does not pass
  `CodexReplies.url`.
- `completed` is true only when `account/login/completed` names this login id with
  `success: true`. Another login's end is ignored. An end that is read before the reply
  to `account/login/start` was handled is kept until the id is known (at most 8).
- The wait ends after `loginTimeout` (10 minutes by default) on the injected clock and in
  real time. The end is looked for every 20 ms at first, then ever more rarely, up to
  every 500 ms. A sign-in that did not end in time is cancelled with
  `account/login/cancel`; a cancel that cannot be written is logged.
- The process is stopped when the sign-in ends, fails or times out, whether or not anybody
  calls `completed`. After a success it gets a grace of 2 s to store the sign-in and exit
  by itself; otherwise none.
- Each request has a deadline of `requestTimeout` on the clock and in real time, and each
  write is bounded by it in real time.
- Nothing of the account is read or kept.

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

The suites for commands, catalog, history and sign-in are `CodexCommandsTests`,
`CodexSessionInputTests`, `CodexRepliesTests`, `CodexCatalogTests`, `CodexHistoryTests`,
`CodexLoginTests` and `CodexAttachmentsTests`. The last one checks real files in a folder
it makes under the temporary directory and removes. The scripted folder of the other
suites does not exist on disk, so their harness names mentions without the disk check
(`CodexHarness.namedOnly`). Their fixtures continue from a start: `review`, `compact`, `fork`,
`revert`, `mcp`, `mcp-login`, `file-search`, `queue`, `background`, `history` and
`catalog`. `login` is a whole script of its own. All are written by hand from the 0.172
schema.

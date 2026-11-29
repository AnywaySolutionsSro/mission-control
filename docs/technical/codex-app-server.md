# Codex app-server: the wire subset

> This area is being rebuilt (structured sessions, spec
> `docs/superpowers/specs/2026-11-29-structured-sessions-design.md` §4.3, §7.2, §7.3). Today the
> code holds the wire layer and the event mapper. `CodexSession` (which drives them) comes next.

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
  sent. The session's writer (X3) must accept requests only in that form, never as a bare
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
  - an MCP tool approval whose names are not shown exactly as sent, whose message is longer
    than the 4 KiB shown, or that also asks for fields or a page;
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
  drops the request before the answer is written: if the write fails, the request cannot be
  answered again, and Codex waits until the turn or the process ends.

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

## Tests

`Tests/MCHostTests/Codex/`: `JSONRPCTests`, `CodexWireTests`, `CodexServerRequestTests`,
`CodexMethodTests`, `CodexLaunchTests` and `CodexVersionGateTests` for the wire layer;
`CodexEventMapperTests`, `CodexItemMappingTests`, `CodexRequestMappingTests`,
`CodexHostileOutputTests`, `CodexUsageTests` and `CodexShownTests` for the mapper. The lines they read are in
`Tests/MCHostTests/Fixtures/agentscript/codex/` (`lines-turn`, `lines-approvals` and
`lines-malformed`), loaded by `CodexFixtures.swift`. The lines are hand-built from the 0.172
schema and the research note, not recorded from a live run.

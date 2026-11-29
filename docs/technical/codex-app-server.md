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
| `CodexEventMapper+Requests.swift` | server requests as approvals, the automatic refusals, `CodexForm` |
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
| `automaticReply(to:id:)` | the refusal for a request the user is never asked about |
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
  `turn/started` for another id ends the running turn as interrupted first.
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
| `fileChange` | tool `Edit`, one row per item: the file or the number of files, the diffs, lines added and removed |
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

- `item/agentMessage/delta` becomes `textDelta`, cut to 65 536 characters. A delta for an item
  that already completed is dropped.
- `item/plan/delta` never becomes `textDelta`. The mapper keeps the plan's text (16 KiB) and
  emits plan steps each time a line completes.
- `item/commandExecution/outputDelta` grows the running command's row. The mapper keeps the
  last 8 KiB and replaces the row at most every 50 ms.
- `turn/plan/updated` is one row with the id `plan`, replaced by each update.
- `turn/diff/updated` corrects the line counts of a patch when that patch has one file and no
  other patch of the turn touches it.

### Requests

Each request the user must decide becomes one `approval`. Its `AgentRequestID` is the JSON-RPC
id: the number, or `s:` and the string.

| Request | Approval |
|---|---|
| command approval | tool `shell` with `{command}`; `network_access` when it names only a host |
| file-change approval | tool `apply_patch` with every change and its whole diff, from the turn's `fileChange` item |
| permissions approval | tool `permissions`, always escalated, never for the session |
| elicitation with `_meta.codex_approval_kind: "mcp_tool_call"` | tool `mcp__<server>__<tool>` with `tool_params` |
| other elicitation | a form (`CodexForm`, flat schemas only) or a page (`http`/`https`, no user part) |
| `request_user_input` | a question, each item with Codex's id and its `secret` flag |

- **Always escalated:** a command with `additionalPermissions`, a `networkApprovalContext` or a
  kind other than `command`; a patch with `grantRoot`; every permissions request.
- **Deny-only (`readable: false`):**
  - a command whose `availableDecisions` lacks `accept`;
  - a patch whose item was not seen in this turn, has an unreadable change or a change of
    an unknown kind, is empty, has more than 64 files, or is over 16 KiB;
  - an MCP tool approval whose names are not shown exactly as sent, or that also asks for
    fields or a page;
  - a question list in which any question or option could not be read, or that has more
    than four questions or four options;
  - a form or page that cannot be shown in full.
- **Session scope** is offered for a command only when `availableDecisions` has
  `acceptForSession` (or is absent), and for a patch. Never for an unreadable request.
- **Not shown:** a command approval of an unknown kind, and every `unsupported` request.
  `automaticReply` answers them: `denied` for the legacy approvals, a decline for the
  command, file-change and elicitation methods, and JSON-RPC error `-32601` for the rest.
- A request whose id is already open is ignored. So is one past 64 open requests, and one
  with a string id that is not plain ASCII. Codex keeps waiting; nothing is allowed.
- `serverRequest/resolved` for a request still open emits `approvalCancelled`. The session
  calls `takeRequest` before it answers, so its own answers cancel nothing.

### Notices, usage and servers

- `warning`, `guardianWarning` and `configWarning` become `notice(.warning)`: one plain line
  of at most 300 characters.
- `hook/completed` with status `failed`, `blocked` or `stopped` becomes a warning code such
  as `hook-failed: stop`. The event name is kept only when it is one Codex defines. The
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

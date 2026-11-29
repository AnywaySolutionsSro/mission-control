# Session engine: structured sessions

> **Being built.** Only the driver contracts, the wire types, the Claude launch and wire codec and the Claude event mapper are in `Sources/`. Nothing drives a session through them yet. This page describes each part as its code lands.

Octopod is moving from a terminal UI in tmux to each agent's structured protocol:

- Claude Code through `claude -p` with stream-json on stdin and stdout;
- Codex through one `codex app-server` per session, JSON-RPC over stdio.

Until the code is merged, the sources of truth are:

- the design: [docs/superpowers/specs/2026-11-29-structured-sessions-design.md](../superpowers/specs/2026-11-29-structured-sessions-design.md);
- the plan: [docs/superpowers/plans/2026-11-29-structured-sessions.md](../superpowers/plans/2026-11-29-structured-sessions.md);
- the spikes: [docs/research/2026-11-28-structured-sessions/](../research/2026-11-28-structured-sessions/).

The engine that runs today is described in [session-engine-tmux.md](session-engine-tmux.md).

## Driver contracts

This part is in `Sources/`. No transport or driver implements the contracts yet, and `HostEngine` does not use them.

The contracts are in `Sources/MCHost/Drive/`. They are immutable, `Sendable` value types and
two protocols.

| File | Types |
|---|---|
| `AgentTransport.swift` | `AgentTransport` (protocol), `TransportSpec`, `TransportEvent`, `TransportFailure`, `AgentExit`, `ProcessIdentity` |
| `AgentSession.swift` | `AgentSession` (protocol), `AgentInput`, `SendReceipt`, `SessionSettingsChange` |
| `AgentEvent.swift` | `AgentEvent`, `AgentReady`, `TurnEnd`, `SessionMetrics`, `AgentLimits`, `AgentNotice` |
| `AgentApproval.swift` | `AgentRequestID`, `ApprovalRequest`, `ApprovalAnswer` |
| `AgentLaunchSpec.swift` | `AgentLaunchSpec`, `AgentFailure` |
| `AgentCommand.swift` | `AgentCommand`, a type alias for the wire's `SessionCommand` |
| `AgentRuntime.swift` | `AgentRuntime`: the closures that make transports and sessions, and the clock |

### Transport

`AgentTransport` is one agent process with line-delimited stdin and stdout.

- `start()` spawns the process and returns the stream of `TransportEvent`s: `line(Data)`,
  `oversizedLine(bytes:)` and `exited(AgentExit)`. `exited` is the last event.
- `write(_:)` writes one line. `closeInput()` closes stdin. `stop(grace:)` ends the process
  and returns its `AgentExit`.
- `identity()` returns the `ProcessIdentity` (pid, process group and start time).
- `TransportSpec` names an executable, an argument array, the whole environment and the
  working directory.

### Session

`AgentSession` is one session's agent. Its `events` stream carries `AgentEvent`s in order and
ends with `exited`. Its methods throw `AgentFailure`: `start`, `send`, `cancelInput`,
`interrupt`, `answer`, `apply`, `perform`, `searchFiles` and `history`. `stop()` returns the
`AgentExit`.

`ApprovalRequest` is what an agent asks before it goes on: a tool call, a question, a plan or
an elicitation. `ApprovalAnswer` is the reply. Their strings and JSON values come from the
agent and are untrusted.

### Failure text

`AgentFailure.message` is the text a user reads. It is fixed for every case and never includes
the case's associated text, which may quote the agent. `versionUnsupported` adds the supported
version, passed through `TextSanitizer.plain` and cut to 64 characters.

### Tests

- `Tests/MCHostTests/Drive/DriveContractTests.swift` implements a stub of each protocol and
  checks the value types and the failure messages.
- `Tests/MCProtocolTests/StructuredWireTests.swift` covers the wire types (see
  [wire-protocol.md](wire-protocol.md#structured-sessions-version-3)).

## Claude: launch and wire codec

`Sources/MCHost/Agents/Claude/Stream/` holds the pure parts of the Claude driver. No session
uses them yet.

**`ClaudeLaunch.swift`** builds the `claude -p` line:

```
-p --input-format stream-json --output-format stream-json --verbose
--include-partial-messages --replay-user-messages --permission-prompt-tool stdio
--permission-mode <mode> (--session-id <uuid> | --resume <id> [--fork-session [--resume-session-at <msg>]])
[--model <m>] [--effort <e>] [--add-dir <d>]…
```

- Modes: `rules` is `default`, then `acceptEdits`, `plan`, and `bypass` is `bypassPermissions`.
  A bypass session gets that mode alone. `--allow-dangerously-skip-permissions` is never passed
  (spec §13), so nothing in the stream can move another session into bypass.
- A session loads what terminal `claude` loads: user and project settings, plugins, skills,
  agents, hooks, MCP servers and CLAUDE.md. The line never has `--bare`, `--settings`,
  `--setting-sources`, `--strict-mcp-config`, `--disable-slash-commands` or
  `--dangerously-skip-permissions`. Tests check this for every mode and conversation kind.
- Checked values:
  - Conversation and message ids must be UUIDs.
  - Model and effort must pass `LaunchRecord.isSafeOption`.
  - Each folder, the executable and the working directory must be an absolute file path with
    no control character (Unicode Cc). There may be at most 64 folders.
- If any value fails, `arguments` returns `[]`. `transportSpec` throws `launchFailed`, naming
  the field and quoting the value (cleaned, at most 80 characters).
- `transportSpec` drops every `CLAUDE*` and `ANTHROPIC*` variable, including `CLAUDECODE` and
  `CLAUDE_CODE_*`, but keeps `CLAUDE_CONFIG_DIR`, as the terminal does.
- `terminalResume` gives the hand-off command: `claude --resume <id> --permission-mode <mode>`.
- `minimumVersion` is 2.1.332.

**`ClaudeWire.swift`, `ClaudeWire+Control.swift`**: `ClaudeInbound.decode(_:)` reads one stdout
line, and it never throws.
- A line that is not a JSON object with a string `type` is `nil`.
- A type Octopod does not read, or a known type that lacks the fields it needs, is
  `unknown(type:)`.
- A line over 8 MiB is dropped, the same bound the transport applies.
- Ids are kept only as 1 to 128 bytes of `[A-Za-z0-9._:-]`. Session ids must be UUIDs, and a
  `system/init` without one is `unknown`. Lists stop at 512 items.
- Every success payload of a `control_response` passes through `ClaudePrivacy.scrubbed`:
  - `account` keeps only `subscriptionType` and `apiProvider`.
  - Email, organisation and account-id members are removed at any depth.
- Free text is kept as the agent wrote it, for the mapper to bound and sanitize.
- `ClaudeInitializeReply` keeps the catalog, the subscription type and the API provider.
- A refused control request's CLI text is never logged. Only its code may be.

**`ClaudeOutbound.swift`** lists every message Octopod can write, as one closed enum.
- `line(requestId:)` returns one JSON line. `ClaudeJSONWriter` writes it with sorted keys and
  every control character escaped, so the line never holds a newline. It cannot fail.
- Effort is set with `apply_flag_settings {settings:{effortLevel}}`.
- An allow sends back only the permission suggestions whose destination is `session`. A
  suggestion that sets the mode to `bypassPermissions` is never sent: bypass is a mode the user
  picks.
- `update_settings` and `mcp_set_servers` are not cases.

Tests: `Tests/MCHostTests/Claude/` (`ClaudeLaunchTests`, `ClaudeWireTests`,
`ClaudeOutboundTests`), against redacted lines from the spike in
`Tests/MCHostTests/Fixtures/agentscript/claude/`. The recorded lines carry placeholder ids
(`00000000-0000-4000-8000-…`), the same id for the same thing in every file.

## Claude: event mapper

`ClaudeEventMapper` (`Sources/MCHost/Agents/Claude/Stream/ClaudeEventMapper.swift`, `+Tools`,
`+Approvals`) turns decoded lines into `AgentEvent`s. It is a pure value, one per session:
`map(_:at:)` takes one `ClaudeInbound` and the time, and `processEnded(_:at:)` takes the exit.
No session uses it yet.

| Line | Events |
|---|---|
| `system/init` | `turnStarted`; `ready` the first time, later `metrics` when the model changed; `mcp` when the servers changed; `notice(.warning("api-key"))` first when `apiKeySource` is not `none` |
| `stream_event` `text_delta` | `textDelta` on the text item of that message block |
| `assistant` text | `item(.assistantText)` |
| `assistant` `tool_use` | `item(.toolCall)` running; `TodoWrite` is `item(.plan)` |
| `user` `tool_result` | the call again, succeeded or failed, with detail, duration, lines added and removed and `userModified`; `TaskCreate` and `TaskUpdate` results are `item(.plan)` |
| `user` with a `uuid` Octopod sent | `item(.userMessage)`, once |
| `command_lifecycle` for such a `uuid` | `inputState`: `queued`, or `delivered` for `started` |
| `control_request` | `approval` (see below) |
| `control_cancel_request` | `approvalCancelled`, for an open request |
| `background_tasks_changed` | `background` with the whole list; a `task_notification` for a listed task removes it |
| `status: compacting`, `compact_boundary` | `notice(.compacting)`; `notice(.compacted)` and `item(.notice)` |
| `hook_response` that failed | `notice(.warning("hook-failed: <name>"))`, never the hook's output |
| `rate_limit_event` | `limits` |
| `result` | `metrics`, then `turnEnded` |
| assistant `error`, `auth_status` | `notice(.authRequired)` for a sign-in error |

Anything else adds no event: control responses, unknown lines, `commands_changed`, `task_started`.

**Turns.** A turn runs from a `system/init` to the next `result`.
- `turnEnded` is `completed` for `success` without `is_error`.
- An assistant `error` earlier in the turn makes it `failed`: `auth` for `authentication_failed`
  and `oauth_org_not_allowed`, `usageLimit` for `rate_limit`, else `other`.
- Otherwise `error_during_execution` is `interrupted`, and any other result is `failed(.other)`.
  The failure text is the result's text, cleaned and cut to 300 characters, or the subtype.
- An interrupted turn first reports every message still queued as `dropped`.
- `startedByAgent` is true when a background task ended (or any task ended while no turn ran)
  and no message of Octopod's arrived before the turn said anything.
- `metrics` carries the model and the list-price cost. It carries no context share:
  `modelUsage` adds up every request of the session, so it is not the context in use.

**When the process ends,** `processEnded` returns `approvalCancelled` for each open request,
`dropped` for each queued message, `turnEnded(interrupted)` if a turn ran, `background([])` if
tasks were listed, and `exited` last, with the stderr tail cleaned. After that `map` returns
nothing. Running tool calls are not closed here: `LiveTimeline` closes them.

**Text and ids.** Every string is the agent's.
- Text passes through `TextSanitizer` and a bound: replies 256 KiB, messages 16 KiB, tool
  detail 4 KiB, summaries 200 characters, names 128.
- A streamed delta is cut to 65 536 characters and otherwise passed on as sent, because an
  escape sequence may span two deltas. `LiveTimeline` cleans the joined text.
- A subagent's lines (`parent_tool_use_id` set) show only its tool calls, each with its
  parent. Its text and its task list are dropped.
- Item ids have one shape per kind: the message's UUID for a message of Octopod's,
  `<message id>:t<n>` for the n-th text block of a message (streamed and final blocks are
  counted alike), `plan`, `notice:claude:<n>`, and the tool id for a call. A tool id that is a
  UUID, contains `:` or is `plan` is not mapped.
- The model and the CLI version must pass `LaunchRecord.isSafeOption`. The working directory
  (`lastCwd`) must be an absolute path of at most 1 024 characters with no hidden character.
- Bounds: 1 024 calls waiting for a result, 256 open requests, 256 queued messages, 128 MCP
  servers, 64 background tasks, 512 streamed text blocks per message.

**Approvals** (`ClaudeEventMapper+Approvals.swift`). `readable` is false when a request cannot
be shown in full, so it can only be denied.
- `AskUserQuestion` is `.question`, readable when `QuestionPrompt.parse` reads it.
- `ExitPlanMode` is `.plan` with the cleaned plan text, readable when the plan is not empty and
  at most 64 KiB.
- Any other tool is `.tool` with its input as sent. It is readable only when its name needed
  no cleaning, because a cleaned name could match a rule written for another tool.
- `offersSessionScope` is true for a readable tool request with a suggestion whose destination
  is `session` and that does not set the mode to `bypassPermissions`.
- An elicitation in `url` mode is readable when the URL is `http` or `https`, has a host and
  no hidden character, and is at most 2 048 characters.
- An elicitation form is readable when the schema has `properties`, at most 32 of them, and
  every property name is clean. Fields are text, number, boolean or choice (an `enum` of 1 to
  64 clean strings); any other kind is `unknown`.
- A request whose id is already open is ignored. Past 256 open requests a new one is not shown.
- `resolved(_:)` tells the mapper the session answered a request.

**`ClaudeUsage.swift`.** `limits` reads a `rate_limit_event` into `AgentLimits`.
- `five_hour` is the 300-minute window and `seven_day` the 10 080-minute one. Any other window
  changes none. Earlier windows are kept.
- The share used is `utilization` times 100, or 100 for a rejected window without one.
- A reset time that is not in the future, or more than 31 days ahead, is left out.
- `rejected` is true when the status is `rejected` and overage is not in use.

Tests: `ClaudeEventMapperTests` (with `ClaudeToolMappingTests`), `ClaudeApprovalMappingTests`
and `ClaudeUsageTests` in `Tests/MCHostTests/Claude/`.

## Updating this page

Each change that lands a part of the new engine documents that part here, in the same commit. Describe only what the code does. The design stays in the spec.

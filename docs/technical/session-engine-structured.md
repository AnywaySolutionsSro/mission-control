# Session engine: structured sessions

> **Being built.** The host starts, resumes, recovers and stops sessions through the drivers ([Engine integration](#engine-integration)), answers approvals over the protocol, and runs each agent under its broker, which the next start re-attaches ([session-broker.md](session-broker.md#the-engines-side)). Not wired yet: the composer's messages after the first prompt, commands and mode switches. This page describes each part as its code lands.

Octopod is moving from a terminal UI in tmux to each agent's structured protocol:

- Claude Code through `claude -p` with stream-json on stdin and stdout;
- Codex through one `codex app-server` per session, JSON-RPC over stdio.

Until the code is merged, the sources of truth are:

- the design: [docs/superpowers/specs/2026-11-29-structured-sessions-design.md](../superpowers/specs/2026-11-29-structured-sessions-design.md);
- the plan: [docs/superpowers/plans/2026-11-29-structured-sessions.md](../superpowers/plans/2026-11-29-structured-sessions.md);
- the spikes: [docs/research/2026-11-28-structured-sessions/](../research/2026-11-28-structured-sessions/).

The earlier engine is gone. What tmux still does (hand-offs, sign-in windows, terminals from before the update) is described in [session-engine-tmux.md](session-engine-tmux.md).

## Driver contracts

This part is in `Sources/`. `SubprocessTransport` implements `AgentTransport`, `ClaudeSession` and `CodexSession` implement `AgentSession`, and `HostEngine` drives sessions through them (see [Engine integration](#engine-integration)).

The contracts are in `Sources/MCHost/Drive/`. They are immutable, `Sendable` value types and
two protocols.

| File | Types |
|---|---|
| `AgentTransport.swift` | `AgentTransport` (protocol), `TransportSpec`, `TransportEvent`, `TransportFailure`, `AgentExit`, `ProcessIdentity` |
| `DurableTransport.swift` | `DurableTransport` (protocol): idempotent writes, `position`, `failure`, pin, checkpoint, `gaps` and `degradation` of a transport behind a broker. See [session-broker.md](session-broker.md#brokertransport) |
| `AgentSession.swift` | `AgentSession` (protocol), `AgentInput`, `SendReceipt`, `SessionSettingsChange` |
| `AgentEvent.swift` | `AgentEvent`, `AgentReady`, `TurnEnd`, `SessionMetrics`, `AgentLimits`, `AgentNotice`. `AgentEvent.policy(CodexPolicy?)` is Codex's: what app-server was last told to run with, emitted on every change for the host to store |
| `AgentApproval.swift` | `AgentRequestID`, `ApprovalRequest`, `ApprovalAnswer` |
| `AgentLaunchSpec.swift` | `AgentLaunchSpec`, `AgentFailure`. `lastAppliedPolicy` is the Codex policy the host stored, used by a restore whose journal was cut; see [codex-app-server.md](codex-app-server.md#restore) |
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
- `Tests/MCHostTests/Drive/AgentScriptTests.swift` covers the scripted agents below.

### Scripted agents

Drivers and the engine are tested against recorded protocol lines, never against a real
`claude` or `codex`. The pieces live in `Tests/MCHostTests/Support/Drive/`.

- **Fixtures.** `AgentScript.swift` parses `.agentscript` fixtures from
  `Tests/MCHostTests/Fixtures/agentscript/`. They are JSON Lines, one step per line: `expect`
  (with `capture`), `expectAny`, `send`, `sendRaw`, `oversized`, `exit` and `signal`. The
  folder's `README.md` describes the format and the redaction rule. The parser is strict: an
  unknown key, two actions on one line, or a step after `exit` is an error that names its line.
- **Transport.** `ScriptedTransport.swift` is an `AgentTransport` that replays a script.
  `written` holds every client line; `unmetExpectations` is empty once the script has run to
  its end; `stopCalls` counts stops. `delayMs` is virtual time (`virtualElapsed`), so nothing
  sleeps. A mismatch records a test issue that prints both lines, unless the transport was
  made with `recordsIssues: false`. An idle script (past its last step) exits on `closeInput`.
- **Broker.** `FakeBroker.swift` is a session's broker in memory, for tests of the host's
  side (see [session-broker.md](session-broker.md#the-hosts-side)). Its `connect` stands in
  for the socket. It keeps a journal, answers `hello` with a welcome and the replay, applies
  each write id once, and can refuse, stall, drop the connection or vanish.
- **Runtime.** `ScriptedRuntime.swift` builds an `AgentRuntime`. Scripts are keyed by the
  executable's file name, and every spawn gets a fresh replay. A `Recorder` keeps every launch
  spec, transport spec and transport. A guard failure is reported at the caller's location.
- **Home guard.** `HomeGuard.swift` follows spec §7.4. It fails a test when a spawn's
  executable, working directory, arguments, environment or extra directories reach the real
  `~/.claude`, `~/.codex` or `~/Library/Application Support/Octopod`. Each value is searched
  for those roots anywhere in its text (inline JSON, `--flag=path`, `~/.codex`) and read as a
  path, relative ones against the working directory. `HOME`, `CLAUDE_CONFIG_DIR`,
  `CODEX_HOME` and `XDG_CONFIG_HOME` may not lie under the real home at all, and the working
  directory may not be the real home; for those variables a plain word is a folder relative
  to the working directory. Escaped slashes (`\/`) in inline JSON are read too. Paths are
  folded in string code, with no URL or file-system call, and symlinks are followed with
  `readlink` one component at a time, stopping at the home: the guard never touches
  anything inside the real home. `ScriptedRuntime` applies it to every spec.
- **Fake executable.** `scripts/fake-agent.py` replays the same format as a real process,
  for the end-to-end script. It always runs isolated (`python3 -I`, also in its shebang).
  `python3 -I scripts/fake-agent.py --self-test` replays every fixture against itself, plus
  an exit status, SIGTERM and SIGKILL, and `scripts/check.sh` runs it.
- **JSON literals.** `Tests/MCHostTests/Support/JSONValue+Literals.swift` lets tests write
  `JSONValue` as string, number, Boolean, array and dictionary literals. There is no nil
  literal; JSON null is `.null`.

## Claude: launch and wire codec

`Sources/MCHost/Agents/Claude/Stream/` holds the pure parts of the Claude driver.
`ClaudeSession` (below) uses them.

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
- An allow sends back only the permission suggestions of type `addRules` whose destination
  is `session` (`isEchoable`). That is what "for this session" says on the card. A suggestion
  for a settings file, a mode switch (bypass among them), added folders or removed rules is
  never sent.
- `refuse(requestId:)` answers a request of the CLI's with `subtype: "error"` and Octopod's
  own fixed text. It is how the session turns down a request it does not handle.
- `update_settings` and `mcp_set_servers` are not cases.

Tests: `Tests/MCHostTests/Claude/` (`ClaudeLaunchTests`, `ClaudeWireTests`,
`ClaudeOutboundTests`), against redacted lines from the spike in
`Tests/MCHostTests/Fixtures/agentscript/claude/`. The recorded lines carry placeholder ids
(`00000000-0000-4000-8000-…`), the same id for the same thing in every file.

## Claude: event mapper

`ClaudeEventMapper` (`Sources/MCHost/Agents/Claude/Stream/ClaudeEventMapper.swift`, `+Tools`,
`+Approvals`) turns decoded lines into `AgentEvent`s. It is a pure value, one per session:
`map(_:at:)` takes one `ClaudeInbound` and the time, and `processEnded(_:at:)` takes the exit.
`ClaudeSession` owns one.

| Line | Events |
|---|---|
| `system/init` | `turnStarted`; `ready` the first time (unless the session called `readyAnnounced(model:conversation:)`); `ready` again, with `item(.notice)` "New conversation" and `metrics` with a context share of 0, when it names another conversation than the one before (`/clear`); otherwise `metrics` when the model changed; `mcp` when the servers changed; `notice(.warning("api-key"))` first when `apiKeySource` is not `none` |
| `stream_event` `text_delta` | `textDelta` on the text item of that message block. A delta without a message id belongs to the main thread's message that is streaming: from its `message_start` to its `message_stop` or the turn's `result`. Outside that, or after a `message_start` without an id, such a delta is dropped |
| `assistant` text | `item(.assistantText)` |
| `assistant` `tool_use` | `item(.toolCall)` running; `TodoWrite` is `item(.plan)`. A `Bash` call carries `summaryIsWhole` (`ClaudeToolSummary.summaryIsWhole`, `Sources/MCHost/Agents/CommandSummary.swift`): true only when the command is one line, holds no `$'`, and its trimmed bytes equal the summary. The transcript parser (`ClaudeTranscriptParser`) sets it the same way |
| `user` `tool_result` | the call again, succeeded or failed, with detail, duration, lines added and removed and `userModified`; an `Agent`/`Task` call with `tokens` from `tool_use_result.totalTokens` (else its last `task_progress`); `TaskCreate` and `TaskUpdate` results are `item(.plan)` |
| `user` with a `uuid` Octopod sent | `item(.userMessage)`, once |
| `command_lifecycle` for such a `uuid` | `inputState`: `queued`, or `delivered` for `started` |
| `control_request` | `approval` (see below) |
| `control_cancel_request` | `approvalCancelled`, for an open request |
| `background_tasks_changed` | `background` with the whole list; a `task_notification` for a listed task removes it. Each task carries `startedAt` (when the mapper first heard of it, from `task_started` or this list, on the host's clock), `toolUseId` (the list's `tool_use_id`, else `task_started`'s) and `tokens` (the last `task_progress`) |
| `task_progress` | the task's `usage.total_tokens`, for a task that was started or listed: the launching `Agent`/`Task` call again (still running) with `tokens` when it waits for its result, and the listed task's count in `background`. A token-only change of `background` goes out at most once per `ClaudeEventMapper.tokenReportInterval` (1.5 s): one inside it is held and sent after the next line past the interval, or with the next `background` a status change sends. Nothing when the count is unreadable or unchanged |
| `status: compacting`, `compact_boundary` | `notice(.compacting)`; `notice(.compacted)` and `item(.notice)` |
| `hook_response` with `outcome: "error"` or a non-zero `exit_code` | `notice(.warning("hook-failed: <name>"))`, never the hook's output. The CLI writes `hook_started` and `hook_response` lines without `--include-hook-events` too |
| `rate_limit_event` | `limits` |
| `result` | `metrics` (cost and context share, see `ClaudeUsage` below), then `turnEnded` |
| assistant `error`, `auth_status` | `notice(.authRequired)` for a sign-in error |

Anything else adds no event: control responses, unknown lines, `task_started` (remembered
only: its start time and `tool_use_id`, at most `ClaudeEventMapper.maxTrackedTasks`, 256,
in `tasksSeen`; `Sources/MCHost/Agents/Claude/Stream/ClaudeEventMapper+Subagents.swift`). A
token count is a whole number from 0 to `TokenCount.max` (2^50); anything else is none. `commands_changed` is read by the session, which holds the lists a catalog is built from (see [Catalog](#catalog-claudecatalog-and-claudeparity)).

**Turns.** A turn runs from a `system/init` to the next `result`.
- `turnEnded` is `completed` for `success` without `is_error`.
- An assistant `error` earlier in the turn makes it `failed`: `auth` for `authentication_failed`
  and `oauth_org_not_allowed`, `usageLimit` for `rate_limit`, else `other`.
- Otherwise `error_during_execution` is `interrupted`, and any other result is `failed(.other)`.
  The failure text is the result's text, cleaned and cut to 300 characters, or the subtype.
- An interrupted turn first reports every message still queued as `dropped`.
- `startedByAgent` is true when a background task ended (or any named task ended while no
  turn ran) and no message of Octopod's arrived before the turn said anything.
- At `result` the mapper forgets the calls still waiting for a result, except a subagent's
  (one with a parent), which may finish after the turn.
- `metrics` carries the model, the list-price cost and the context share (`ClaudeUsage`,
  below), each over its last known value.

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
  parent. Its text and its task list are dropped. A call whose parent is not a tool id (see
  below) is dropped.
- Item ids have one shape per kind: the message's UUID for a message of Octopod's,
  `<message id>:t<n>` for the n-th text block of a message (streamed and final blocks are
  counted alike), `plan`, `notice:claude:<uuid or digest>`, and the tool id for a call. A
  notice row's id comes from its line alone (`ClaudeEventMapper.noticeId`): the line's
  `uuid`, or without one a 64-bit FNV-1a digest of the whole line, as 16 hex digits. So the
  same line read again, live or from a journal, is the same row. The "New conversation" row
  of a `/clear` is `notice:claude:conversation:<the new conversation's id>`. Two lines without a `uuid`
  that are alike in every member share one row. A tool id that is a
  UUID, contains `:` or is `plan` is not mapped.
- The model and the CLI version must pass `LaunchRecord.isSafeOption`. The working directory
  (`lastCwd`) must be an absolute path of at most 1 024 characters with no hidden character
  and no `.` or `..` component.
- Bounds: 1 024 calls waiting for a result, 256 open requests, 256 queued messages, 128 MCP
  servers, 64 background tasks, 512 streamed text blocks per message.

**Approvals** (`ClaudeEventMapper+Approvals.swift`). `readable` is false when a request cannot
be shown in full, so it can only be denied.
- `AskUserQuestion` is `.question`, readable when `QuestionPrompt.parse` reads it.
- `ExitPlanMode` is `.plan` with the cleaned plan text. It is readable when the plan is not
  empty, is at most 64 KiB, and the input has no member other than `plan` and `planFilePath`.
  A member the card does not show (`allowedPrompts`) makes the plan deny-only.
  `planFilePath` is the CLI's note of where it saved the plan: it is tolerated, not shown,
  and never sent back.
- Any other tool is `.tool` with its input as sent. It is readable only when its name needed
  no cleaning, because a cleaned name could match a rule written for another tool, and when
  the card accounts for every member of its input (`Headline.showsWholeInput`): an allow
  sends the input back whole. For Bash the known members are `command`, `description`,
  `timeout`, `run_in_background` and `dangerouslyDisableSandbox`; any other makes the
  request deny-only, and so do the other cases `Headline.showsWholeInput` refuses (see the
  approval broker).
- A Bash request whose `dangerouslyDisableSandbox` is anything but absent, null or `false`
  is `alwaysEscalate`: no rule and no phone allows it, and it is never offered for the session.
- `offersSessionScope` is true for a readable tool request, not always-escalate, with an
  `addRules` suggestion whose destination is `session` (`ClaudeOutbound.isEchoable`, the same
  test the allow uses). In the recorded prompts Claude's session suggestions switch the mode
  or add folders, so they are not offered.
- An elicitation's form is built by `FormSchema.prompt(message:schema:url:)` and by nothing
  else, so the mapper and the approval broker read a schema the same way (see
  [Forms](#forms-formschema)). No mode, or `form`, is a form. In `url` mode the form has the
  page and no fields, and a schema sent along is ignored. Any other mode gives no form. A schema or page `FormSchema` refuses gives no form.
- The request carries the server's message as sent, not cleaned, so the broker can compare
  it with the form's (`FormSchema.carries`). A message over 16 KiB is carried cut and
  cleaned instead, with no form.
- An elicitation is readable when it has a form that passes `FormSchema.isShownInFull` and
  `FormSchema.carries`, and the server's name needed no cleaning and is at most 64
  characters. So these are all deny-only: a title that would be cut; `default`, `pattern`,
  `const`, `oneOf` and the other keywords `FormSchema` lists, on a property or on the
  schema; a message cut at 1 000 characters or at 4 000 bytes; a server name with hidden
  characters or one that is cut.
- A message with line breaks is shown on one line, the breaks as spaces. Every word is
  there, so such a form can be accepted.
- A request whose id is already open is ignored. Past 256 open requests a new one is not
  shown. `ClaudeSession` refuses both, so the CLI does not wait (see below).
- `resolved(_:)` tells the mapper the session answered a request.

**`ClaudeUsage.swift`.** `limits` reads a `rate_limit_event` into `AgentLimits`: the window
`rateLimitType` names and every window of its `unifiedWindows` map.
- `ClaudeWindows` reads the names: `five_hour` is the 300-minute window, `seven_day` the
  10 080-minute one, and `seven_day_<model>` that model's own weekly window (`UsageWindow.model`).
  Any other name changes no window. Earlier windows are kept.
- `isUsingOverage` becomes `AgentLimits.usingOverage`.
- `limits(usageReply:at:)` reads `get_usage`'s `rate_limits` the same way, for the usage probe
  ([health-and-housekeeping.md](health-and-housekeeping.md#usage-probes)).
- The share used is `utilization` times 100, or 100 for a rejected window without one.
- A reset time that is not in the future, or more than 31 days ahead, is left out.
- `rejected` is true when the status is `rejected` and overage is not in use.

`metrics` reads a `result` into `SessionMetrics`, over the metrics known before it: a number
the `result` does not report keeps its last value, so a turn's end never blanks the context
share or the cost.
- The cost is `total_cost_usd`, a list-price estimate, capped.
- The context share is `ClaudeResult.contextTokens` over the model's context window, capped
  at 100. `contextTokens` is the sum of the last entry of `usage.iterations` (input, cached
  input and output tokens: what the turn's last request held), or else
  `first_request_input_tokens`. The window is `modelUsage[<the session's model>].contextWindow`,
  or the only entry's when one model is listed. With several models and none the session's,
  the share is not computed. `modelUsage`'s own token counts are never used: they add up
  every request of the session.
- `ClaudeEventMapper.contextMeasured(_:)` sets the share from a `get_context_usage` answer
  (see [Commands](#commands-claudecommandsswift)).

Tests: `ClaudeEventMapperTests`, `ClaudeToolMappingTests`, `ClaudeApprovalMappingTests` and
`ClaudeUsageTests` in `Tests/MCHostTests/Claude/`, with `ClaudeMapperHarness.swift`.
`lines-live-turn.jsonl` is one recorded turn, redacted: it shows that a turn's deltas and its
final `assistant` line carry the same message id. `theRecordedLinesNameNoPersonalData` scans
every file under the folder, at any depth, except the `.agentscript` files, which
`AgentScriptTests` scans.

## Claude: session driver

`ClaudeSession` (`Sources/MCHost/Agents/Claude/Stream/ClaudeSession.swift`, `+Control`, `+Files`,
`+Approvals`, `+Start`, `+Restore`, `+Durable`) is the actor that drives one `claude -p` process through an `AgentTransport`. It
conforms to `AgentSession`. The host does not create one yet.

`ClaudeSession.make(spec:makeTransport:clock:requestTimeout:log:)` builds the session for a
launch spec. It takes the launch line from `ClaudeLaunch.transportSpec` and passes the
environment through `AgentEnvironment.scrubbed` again, whatever the caller put in the spec:
no `CLAUDE*` (except `CLAUDE_CONFIG_DIR`), `ANTHROPIC*`, `CODEX*`, `OPENAI*`, `AZURE_OPENAI*`,
`AI_AGENT*` or `MC_*` variable reaches the process, and no variable ending in `_API_KEY`,
`_API_BASE`, `_API_URL`, `_API_HOST` or `_BASE_URL` (`AgentEnvironment.strippedPrefixes`,
`strippedSuffixes`): no provider's key, base URL or organisation, whichever provider. The
terminal windows are scrubbed by the same lists, without case, and of every other secret
besides (`TmuxController.isLeakedVariable`).

### Start and the handshake

`start()` first asks a transport that is a `ReplayingTransport` for its replay. When there is
one, the process was already running: the session is restored from the journal and no
`initialize` is sent (see [Restore](#restore)). Otherwise:

`start()` spawns the process, sends `initialize` and waits for the reply. Only the answer to
that request id counts, and only while no shutdown is under way. The reply is judged by the
task that reads the lines, so `ready` and `catalog` go out before anything the process
writes after it. The checks run in this order, and a failure stops the process
(`stop(grace: 0)`) before `start()` throws:

| Check | Failure |
|---|---|
| The process spawned | `launchFailed` |
| A reply came before the deadline and the process is still there | `handshakeFailed` |
| The reply is an object | `handshakeFailed` |
| `claude_code_version` is 2.1.332 or newer | `versionUnsupported` (found `unknown` when the reply names none) |
| `account.apiProvider` is `firstParty` and `account.subscriptionType` is set | `apiKeyInUse` |
| `current_permission_mode`, when present, is one of the four known modes | `handshakeFailed` |
| it is bypass only for a session launched in bypass | `refused("bypass not launched")` |

Then the session emits `ready` and `catalog`.
- `ready` comes from the reply, because `system/init` arrives only after the first message.
  It carries the launched conversation id, the launch spec's model, the reply's mode,
  version and subscription type. The mapper is told (`readyAnnounced`), so the first
  `system/init` adds no second `ready`.
- A fork is the exception: its conversation id is new, and only its first `system/init`
  names it. `start()` then emits `catalog` alone and `ready` comes with that init.
- `catalog` lists the reply's commands (all passthrough), agents and models, cleaned and
  bounded to 512 entries each. A command or agent name that would have to be cleaned is left
  out, because the name is what gets sent. Bypass is among the modes only for a session
  launched in bypass.

### Every `system/init`

Each `system/init` is checked before the mapper sees it:

- `apiKeySource` must be `none`. Anything else, or none at all, is `apiKeyInUse`.
- `permissionMode` must not be `bypassPermissions` in a session that was not launched in
  bypass.
- The first init must name the launched conversation (compared without case), unless a
  clear command was written as the start of that turn: `perform(.newConversation)`, or a
  message whose first word is `/clear` or `/` plus an alias the CLI listed for its `clear`
  built-in (`ClaudeSession.isClear`). A clear that the CLI takes into a running turn, or
  whose line was not written, lifts nothing. A later init may name another: `/clear` starts
  a new conversation, and the mapper reports it as `ready`.

A session that fails one is stopped for good. The init is not mapped, nothing the process
writes afterwards is shown, every waiting request fails, the process is stopped with no
grace, and every later call throws the same failure.

**The API-key window.** The CLI writes its first `system/init` only after the first `user`
line. So when the `initialize` reply looked like a subscription and the init then names an
API key, that one message has already been written, and the CLI may have begun a model
request with it before the process is killed. The session cannot close this window from the
stream: no recorded control request names the key source before the first message. What it
does guarantee is that nothing of that turn is shown, no request of it is answered and no
further message is sent.

### Lines

One task reads the transport. For each line it first waits for room in the session's
`AgentEventQueue` (`Sources/MCHost/Drive/AgentEventQueue.swift`), then decodes the line and
handles it on the actor.

- `events` is fed from that queue. At most 4 096 events wait for the consumer. Past that the
  session reads no line, the transport's own queue fills and the pipe pushes back on the CLI.
  No `control_response` is read then either, so a request of Octopod's can time out while
  the consumer is behind. `stop()` lifts the wait, so what the transport still holds is read
  to its end.
- A consumer that cancels abandons the queue, and the session then runs its one shutdown
  (the same as `stop()`, without the interrupt). A session under a broker detaches instead
  ([Under a broker](#under-a-broker)).
- A `control_response` goes to the request that waits for it (`ControlCorrelator`). One
  that matches no open request is counted.
- A `control_request` goes to the approval path (below). A refusal is written from a task
  of its own, so a process that does not read its input cannot stop the reading of its
  output. Refusals are written one after the other, so a burst from a process that reads
  its input is answered in order. At most 256 may wait; one more ends the session as
  unresponsive. A process that reads nothing is stopped sooner, by the first write that
  times out. A refusal that was written counts as the request's answer (`answeredRequests`).
  One that could not be written is not dropped in silence: the session emits
  `notice(.warning("unanswerable-request"))`, unless it is being stopped.
- An oversized line is `notice(.oversizedLine)`. The first one in a session is followed by
  `notice(.warning("history-incomplete"))`: a line of the process is gone for good. The
  warning is raised once per session, and also by an exit whose `lost` is above 0 when no
  line was dropped before. A restored session raises it at the same places.
- Everything else goes to the mapper.
- A line that is not JSON, and a type Octopod does not read, are counted by kind. At most 32
  kinds are counted by name; the rest count together. The counts are logged once, when the
  process ends.
- When the process ends, every waiting request fails with `notRunning`, the mapper's last
  events go out and `exited` is the last event, with the stderr tail cleaned. A transport
  stream that ends without `exited` counts as a crash.

The log gets the session id, counts, request subtypes and the CLI's error codes. It never
gets a line's text, a tool's input or the CLI's error message.

### Messages and settings

| Call | Wire | Notes |
|---|---|---|
| `send` | a `user` line whose `uuid` is the message's `clientId` | `injected` when a turn runs, or when an earlier message was sent and its turn has not begun; else `startedTurn`. Text of 1 byte to 1 MiB. `queueForNextTurn` is `unsupported`. Image mentions are attached as content blocks (see [Images](#images-claudeattachments)); other mentions are not read: the text goes as typed. A message whose first word is `/` plus a name in `ClaudeParity.notAsText` is `refused("Use the command palette for /<name>")`. Sends go out in the order they were made: each waits for the one before it |
| `cancelInput` | `cancel_async_message` | only for a message this session sent; `dropped` is reported only when the reply says `cancelled: true`, and the message is then no longer counted as queued |
| `interrupt` | `interrupt` | the CLI then withdraws open requests and ends the turn |
| `apply(.model)` | `set_model` | the name must pass `LaunchRecord.isSafeOption` |
| `apply(.effort)` | `apply_flag_settings {settings:{effortLevel}}` | same check |
| `apply(.mode)` | `set_permission_mode` | bypass throws `unsupported("restart required")` unless the session was launched in bypass |
| `apply(.thinkingTokens)` | `set_max_thinking_tokens` | 0 to 1 000 000, or `nil` |
| `perform`, `searchFiles`, `history` | see [Commands](#commands-claudecommandsswift) | |

The session remembers the ids of its last 1 024 messages; the mapper shows a `user` line or
a `command_lifecycle` only for one of those.

### Catalog: `ClaudeCatalog` and `ClaudeParity`

`ClaudeParity` (`Sources/MCHost/Agents/Claude/Stream/ClaudeParity.swift`) is spec §9.1 as
data. Its keys are the names of the CLI's built-in commands, without the slash. Every string
in it is Octopod's own.

| Table | What a built-in in it is | Names |
|---|---|---|
| `native` | `Route.native(<SessionCommand.Name>)` | `context`, `usage`, `cost`, `stats`, `status`, `mcp`, `permissions`, `hooks`, `memory`, `rewind`, `add-dir`, `export`, `reload-plugins`, `reload-skills` |
| `ui` | `Route.ui(<Surface>)` | `model`, `effort`, `plan` (the mode switch), `resume`, `rename`, `help`, `todos` (the plan surface), `exit` |
| `terminalOnly` | `Route.terminal(reason:)`, with the reason shown | `login`, `logout`, `plugin`, `sandbox`, `privacy-settings`, `install-github-app`, `feedback` |
| `hidden` | not in the catalog | `color`, `focus`, `vim`, `theme`, `terminal-setup`, `statusline`, `keybindings`, `ide`, `heapdump`, `extra-usage` |
| `changesUserConfig` | passthrough, with `changesUserConfig: true` | `config`, `output-style`, `autocompact`, `advisor`, `import`, `agents`, `fast` |

- A built-in in no table is passthrough.
- `overlaps` is the set of names in more than one table. A test keeps it empty.
- `summaries` holds the words for the rows Octopod adds itself (`ownRows`): one for every
  name of `native`, `ui` and `terminalOnly`.
- `needsPresence(_:)` says whether a `SessionCommand` needs a presence proof from a
  laptop. It is one `switch` over every command, with no default, so a new command does not
  compile until it is decided. True for: `rewindFiles` (not its dry run),
  `rewindConversation`, `fork`, `mcpReconnect`, `mcpToggle`, `mcpLogin`, `reloadPlugins`,
  `reloadSkills`, `addDirectory`, `memoryMode` and `unknown`. The driver does not check
  presence. `ClientMessage.runCommand` carries the proof, and the engine is to check it with
  this function before it calls `perform`. Nothing calls it yet.
- `notAsText` is the set of names `send` refuses as a message's first word, typed as the
  name itself or as an alias the CLI lists for that built-in, compared without regard to case
  (`paletteOnlyCommand`: `/Mcp` and `/LOGIN` are refused as `/mcp` and `/login`; whether the
  CLI itself resolves another case is live check 1.14, and a refusal too many is the safe
  side). The refusal names the built-in in lower case: `presenceText`
  (`rewind`, `add-dir`, `reload-plugins`, `reload-skills`, `mcp`, `permissions`), every
  `terminalOnly` name and every `hidden` name. Typed as text they would go round the
  presence check or reach a command Octopod does not offer. `/compact`, `/clear` and the
  other passthrough commands are still sent as typed.

`ClaudeCatalog.make(sessionId:reply:mcp:launched:)`
(`Sources/MCHost/Agents/Claude/Stream/ClaudeCatalog.swift`) builds the `SessionCatalog`. The
session sends it as `catalog` after `ready`, and again when the CLI lists its commands
again. Every string of the CLI's is untrusted, and a project's files decide some of them (a
command file's name and description):

- **Names.** A command's or an agent's name is kept only when it is 1 to 128 bytes of
  `[A-Za-z0-9._:-]` and starts with a letter or a digit. It is what gets sent, so it is never
  cleaned: an entry whose name does not fit is left out. A repeated name is left out.
- **Text.** Descriptions are cut to 200 characters and hints to 120, both through
  `TextSanitizer.plain`. Lists: 512 commands, agents and models, 8 aliases, 16 efforts.
- **Routes.** The tables apply by exact name, and only to an entry the CLI marks `builtin`.
  Any other entry is passthrough with `changesUserConfig: false`: `custom`, or `skill` when
  its name has a `:` (a plugin's `<plugin>:<name>`). The reply does not say which entries
  are skills, so that is the only sign used.
- **No stand-ins.** An entry that is not a built-in is left out when its name is a
  built-in's, an alias of one, or one of Octopod's own rows. Its aliases lose the same
  names. So a command file called `login` or `context` never takes that row.
- **Octopod's rows.** After the CLI's rows come the `ownRows` the CLI did not list, with
  source `octopod`. The headless CLI does not list every command its TUI has.
- **Modes.** `rules`, `acceptEdits`, `plan`, and `bypass` only for a session launched in it.
- **Models.** As before: an id that passes `LaunchRecord.isSafeOption`, once.

The catalog is data for the palette. Building it runs nothing, and nothing the CLI lists
starts a command: a command runs when the host calls `perform` or `send`.

**When the list changes.** The session keeps what the CLI last listed
(`ClaudeCatalog.Listing`: commands, agents, models). `relisted(_:)` replaces the lists a
body carries and sends a new `catalog` when the result differs:
- a `system` line with subtype `commands_changed` (its `commands`);
- the answer to `reload_plugins` (its `commands` and `agents`).

A list that is not an array changes nothing. Before the handshake there is nothing to
change, and the line is counted in the log.

### Commands: `ClaudeCommands.swift`

`perform(_:)` (`Sources/MCHost/Agents/Claude/Stream/ClaudeCommands.swift`) runs one
`SessionCommand`. It needs a running session. Each command is one control request with the
session's deadline, or one bounded write. `ClaudeReplies`
(`Sources/MCHost/Agents/Claude/Stream/ClaudeReplies.swift`) reads every answer.

| Command | Wire | Output |
|---|---|---|
| `compact(instructions:)` | a `user` line `/compact <instructions>` | `done` |
| `newConversation` | a `user` line `/clear` | `done`; the next init names the new conversation |
| `rewindFiles(itemId:dryRun:)` | `rewind_files {user_message_id, dry_run}` | `rewindPreview` for a dry run; `done` for a confirmed rewind, `text` for one the CLI did not confirm |
| `mcpList` | `mcp_status` | `mcp`; the list also goes out as an `mcp` event |
| `mcpReconnect`, `mcpToggle` | `mcp_reconnect`, `mcp_toggle` | `done` |
| `mcpLogin` | `mcp_authenticate {serverName}` | `openURL` with the page to open (`authUrl`, only a plain `https` address, `ClaudeReplies.signIn`); `mcp` with the servers as they are when the answer says `requiresUserAction: false`. See [mcp-servers.md](mcp-servers.md#signing-in) |
| `context` | `get_context_usage` | a table: the total, then a row per category. The share goes out as `metrics` |
| `memoryFiles` | `get_context_usage` | a table of its `memoryFiles`: path, kind, tokens |
| `usage` | `get_usage` | a table: list-price cost, lines, plan, the 5-hour and 7-day windows |
| `status` | `get_settings` | a table: `applied.model`, `applied.effort` |
| `permissionRules` | `list_permission_rules` | a table: behaviour, rule, source, "not in effect" |
| `hooks` | `get_hooks_listing` | a table: event, matcher, kind, what runs, where configured |
| `stopTask`, `taskOutput` | `stop_task`, `get_task_output` | `done`; `text` |
| `reloadPlugins` | `reload_plugins` | `done`; a new `catalog` when the lists changed |
| `reloadSkills` | `reload_skills` | `done`; the CLI then sends `commands_changed` |
| `review`, `rewindConversation`, `fork`, `addDirectory`, `export`, `goal`, `memoryMode`, `queueList`, `queueDelete`, `cleanBackground`, `unknown` | none | throws `unsupported(<name>)` |

A fork, a folder added and an export are the engine's work (a relaunch, or the host's own
rendering); the driver has no request for them.

**Checks before the wire.**
- **Typed commands** (`/compact`, `/clear`) are written only between turns: while a turn
  runs, or a message was sent and its turn has not begun, they throw
  `refused("turn running")`, because the CLI would take the line into the running turn. The
  argument is trimmed and may have several lines. It must have at most 8 000 bytes; hidden
  characters are removed (`TextSanitizer.multiline`), and an argument with nothing left is
  `refused("argument")`. The line has a new `uuid` that the session does not keep, so its
  echo is not shown as a message.
- **Rewind.** The item id must be a UUID (the id of a user message).
  - The rewind itself is sent only for the message whose dry run the session last recorded
    (`refused("preview first")`), and only between turns (`refused("turn running")`).
  - A dry run is recorded only when its answer says `canRewind: true` and lists the files
    (`filesChanged` is an array), no turn runs or is awaited when the answer comes, and no
    `system/init` or `result` arrived while it was in flight. A dry run that is not recorded
    still returns its preview.
  - Every `system/init` and every `result` voids the recorded dry run. One preview allows
    one rewind.
  - `canRewind: false` is `refused("cannot rewind")`. A dry run whose answer does not say,
    or lists no files, is `refused("unreadable answer")`. A rewind whose answer does not say
    returns `text("The rewind was sent, but the agent did not confirm it.")`: it was sent,
    so it is neither `done` nor a failure to retry.
- **Server names** must have no hidden character and at most 128 characters
  (`refused("server name")`), and must be a server the CLI listed, in its last `mcp_status`
  answer or its last `system/init` (`refused("unknown server")`). **Task ids** must be
  identifiers (`ClaudeWireRead.identifier`).

**Answers.** `ClaudeReplies` is tolerant and bounded: an entry of the wrong kind is skipped,
tables have at most 512 rows, cells are sanitized and cut (200 characters, paths 1 024), and
a count must be a whole number of zero or more.
- **Unreadable is not empty.** Each reader returns nil when the answer's main member is
  missing or of the wrong kind (`suggestions`, `mcpServers`, `categories`, `memoryFiles`,
  `rules`, `hooks` as arrays; `session`, `applied` as objects; `output` as a string). The
  command then throws `refused("unreadable answer")` and the log counts
  `unreadable-answer`. An `mcp_status` answer that cannot be read changes neither the
  session's server list nor any client's.
- A server whose name would have to be cleaned is left out of the `mcp_status` list.
- `status` reads only `applied.model` and `applied.effort`. The answer's `effective` and
  `sources` members hold the user's settings files, which may carry secrets: they are never
  read.
- Rules are shown with `TextSanitizer.reveal`: a hidden character becomes a visible token.
  A hook row shows its `displayText` the same way: the label the CLI's own `/hooks` menu
  shows. A hook's `commandText` and `editable` members are never read. Text cut to its cell
  ends with `…`.
- Task output is `TextSanitizer.multiline`, at most 16 KiB from its end.
- The context share is the answer's `percentage` when it is a number from 0 to 100, else
  `totalTokens` over `maxTokens`, capped at 100.
- The shapes follow the control schema inside the CLI binary. No live answer was recorded
  for them: the fixtures are hand-written. A member the CLI names differently reads as absent.

**File search.** `searchFiles(_:)` (`ClaudeSession+Files.swift`) sends
`file_suggestions {query}`. The query has at most 256 bytes and no hidden character; an
empty one is allowed. A match is kept when its path is relative, has no empty, `.` or `..`
component, no hidden character, does not start with `~` and has at most 1 024 bytes. A
directory's trailing separator is removed. At most 64 matches, each once. When the answer
names the folder its paths are relative to (`cwd`), it must be one of three: the session's
folder, that folder's real path (resolved once per session), or the folder the agent itself
named as `cwd` in its last `system/init`. Otherwise there are no matches. The third is the
agent's word, so a match is only ever a relative path for the mention picker, never a file
the host opens.

### Images: `ClaudeAttachments`

An image may also come from the host's upload folder for the session (`AgentLaunchSpec.uploadFolder`), named by its absolute path: `ClaudeAttachments.located` opens a file directly in that folder (`uploadName`: one clean component) through its real path, with no symlink followed. `CodexAttachments.paths` does the same for a Codex image; a file mention is never taken from there.

`send` attaches the images a message names
(`Sources/MCHost/Agents/Claude/Stream/ClaudeAttachments.swift`). `AgentInput` carries no
bytes: a `Mention` of kind `image` names a path relative to the session's folder, and the
driver reads the file.

- The path must be relative, with no empty, `.` or `..` component and no hidden character.
- The file is opened under the folder's real path with `O_NOFOLLOW_ANY`: no symlink is
  followed anywhere. Only a regular file is read.
- At most 10 images, 3 MiB each and 5 MiB together, so the encoded line stays under the
  transport's 8 MiB.
- The media type is read from the first bytes: PNG, JPEG, GIF or WebP. The file's name
  plays no part. Anything else is refused.
- The first image that fails refuses the whole message with `refused("image path")`,
  `"image unreadable"`, `"image too large"`, `"image type"` or `"too many images"`. Nothing
  is written. A read that fails part-way is `"image unreadable"`.
- Files are read off the session's executor, for at most `writeTimeout` of real time; a
  longer read is `refused("image unreadable")`. Mentions of other kinds are not read.
- A later message does not overtake one whose images are still being read (`sendTail`).

Uploaded composer attachments (see [artifacts-attachments-ports.md](artifacts-attachments-ports.md))
live outside the session's folder and are still named by path in the message's text.

### History: `ClaudeHistory`

`history()` returns the conversation as the CLI's transcript has it
(`Sources/MCHost/Agents/Claude/Stream/ClaudeHistory.swift`). `claude -p --resume` replays
nothing and the protocol has no history call.

- The file is `<projects>/<project>/<conversation id>.jsonl`. `<projects>` is
  `$CLAUDE_CONFIG_DIR/projects` when the session's environment sets that variable to an
  absolute path, else `$HOME/.claude/projects`. With neither, `history()` throws
  `unsupported("history")`: the driver never falls back to the host process's own home.
- The conversation id must be a UUID. `TranscriptTailer` refuses a symlink, a file that is
  not regular or not the user's, and a real path outside the projects folder.
- It reads at most 16 MiB, from the end of a longer file, with `ClaudeTranscriptParser`, and
  returns at most the newest 4 096 items: each id once, in the place it first had, with what
  it last was.
- The conversation is the one the last `system/init` named; before any init, the launched
  one. For a fork before its first init it is the source conversation, cut after the item
  the fork starts at. When that item is not among those read (it is older than the 16 MiB
  or the 4 096 items), no message of the source is shown: the history is one notice,
  "The conversation before this fork is too long to show here."
- The read runs off the session's executor and does not need a running process. It may
  take at most the session's request timeout in real time; then `history()` throws
  `timedOut("history")`.
- `ClaudeFiles` holds the two file readers (images, history), so a test can use a slow one.
- Nothing is watched afterwards.

### Control requests and deadlines

`ControlCorrelator` (`ControlCorrelator.swift`) holds the requests Octopod sent and that
have no answer yet. Ids are `octopod_<n>`.

- A request is opened before its line is written, so an answer that arrives during the
  write is kept for the caller.
- At most 64 requests are open at once. One more is `refused("too many requests")`.
- `reserve(_:)` and `reserve(through:)` move the counter past ids a journal names
  ([Restore](#restore)), up to 2^53.
- Each request has a deadline: the session's `requestTimeout` (30 s by default) of awake
  time, measured on `awake` (`SleepSafeClock`, `Sources/MCHost/Drive/SleepSafeClock.swift`).
  The app passes `SleepSafeClock.system` (`CLOCK_UPTIME_RAW`, which stands still while the
  Mac sleeps), so an hour of sleep times out no request. A session given no `awake` clock
  measures on its injected `clock`, as the tests' fake clocks expect. While any request is
  open, a watchdog task compares the deadlines with that clock every `requestTimeout / 8`
  (1 ms to 100 ms). A request past its deadline fails
  with `timedOut(<subtype>)`. The session goes on, and a late answer is counted and dropped.
- A refusal by the CLI is `refused(<error_code>)`, or `refused("error")` without a code.
- A line the transport refuses as too long is `refused("line too long")`. Any other write
  failure is `notRunning`. A write that fails because the session was already stopped for
  cause fails with that cause.
- Every write is bounded in awake time (`writeTimeout`, 10 s by default), whatever the
  injected clock does. `BoundedWork.run` waits on a `SuspendingClock`
  (`BoundedWork.suspendingSleep`, `Sources/MCHost/Drive/AgentEventQueue.swift`), so a
  write under way when the Studio sleeps is not late the moment it wakes: a process that stopped reading its input blocks the transport's
  write. A write not done in time is `timedOut("write")`; the line may still be written
  later.
- **The first write that times out ends the session** (`unresponsive`): the input is marked
  stuck, so no later write is tried; the session emits `notice(.warning("unresponsive"))`,
  fails every waiting request and stops the process. Every later call throws
  `timedOut("write")`.
- For `send`, `timedOut("write")` means "may not have been sent", not "failed": the id
  stays one of the session's messages, so if the line did land, what the process says of it
  is still shown. A caller must not send the same text again by itself. A message whose
  write failed any other way is not counted as sent. Under a broker, a `notRunning` write
  (the link or the process went away, as when the app quits mid-send) may also have been
  journaled, and counts the same way. The engine asks the driver through
  `AgentSession.mayHaveReached(after:)` (`ClaudeSession+Durable.swift`,
  `CodexSession+Durable.swift`, which answer with `mayHaveLanded`); a driver without a
  broker says only a time-out may have landed (the protocol's default).
- The injected clock must move. With a clock that stands still no request expires; writes
  and `stop()` are still bounded, in real time. `AgentRuntime.clock` says the same.

### Approvals

`ClaudeSession+Approvals.swift`. When a `control_request` arrives:

| Request | What the session does |
|---|---|
| One the mapper shows | keeps it as open, with the CLI's `permission_suggestions`, and emits `approval` |
| A subtype Octopod does not handle, or a known one without its fields | writes `refuse` (an error) and emits `notice(.warning("unsupported-request"))` |
| An id that is already open | emits `approvalCancelled` for it, forgets it and writes a deny: what the user reads may no longer be what the CLI asks |
| One past the mapper's 256 open requests | writes a deny (a decline for an elicitation) |
| One with no usable id | cannot be answered: emits `notice(.warning("unanswerable-request"))` and counts it |

`answer(_:with:)` writes only for a request that is open in the session and in the mapper
and has no answer being written. An id that already has its answer throws
`refused("already answered")`. Anything else throws `refused("unknown request")` and
writes nothing: an id the process never sent, or one the CLI withdrew. The
request is closed only after its line was written; a failed write leaves it open. A write
that timed out ends the session, so nothing is answered after it.

| Request | Answer | Line |
|---|---|---|
| tool | `allow(.once)` | `allow` with the tool's own input as `updatedInput`, unchanged. Every member of it is on the card (see the mapper) |
| tool | `allow(.session)` | the same, plus the CLI's session-scoped `addRules` suggestions as `updatedPermissions`; refused when the request did not offer session scope |
| tool, plan | `deny(message)` | `deny` with the note, cleaned and cut to 4 KiB, or "The user denied this request." |
| plan | `allow(.once, switchMode:)` | `allow` whose `updatedInput` holds only `plan`; then `set_permission_mode` when a mode was chosen (`rules` or `acceptEdits` only) |
| question | `answers` | `allow` with the input plus `answers` (`QuestionPrompt.updatedInput`), after `QuestionPrompt.validated` |
| question | `skipQuestion`, `deny` | `deny` with "The user skipped the question" |
| elicitation | `form(accepted: true, values)` | `accept`, with `content` when the form has fields, after `FormSchema.validated` |
| elicitation | `form(accepted: false)`, `deny` | `decline`, no content |

- An allow, a question's answers and an accepted form need a request the mapper marked
  readable. Otherwise the answer is refused and the request stays open for a deny.
- A tool allow also needs an input that is a JSON object.
- A plan is never approved "for this session", so no suggestion goes back with it, and never
  into bypass or plan mode. A plan with any member the card does not show is not readable.
- Any other pairing of request and answer is `refused("answer does not fit the request")`.
- A mode switch that fails after a plan's approval does not fail the answer: the session
  emits `notice(.warning("mode-switch-failed"))`.

### Restore

`ClaudeSession+Restore.swift`. A session's broker journals every line of the process (`in`)
and every line written to it (`out`); see
[session-broker.md](session-broker.md#replay-contract). A host that attaches to a process
that is already running gets them as a `TransportReplay`, and the session folds them instead
of shaking hands (spec §6a.2, R22).

`start()` calls `transport.start()`, then `replay()`.

- A broker's transport (`DurableTransport`) bounds its own attach: retries, a busy broker's
  30 s, the replay's 60 s. The session sets no shorter wait. When `replay()` is nil and
  `failure()` is set, the broker was never reached: `start()` throws
  `launchFailed("broker")` and writes nothing.
- Any other replaying transport must hand the replay over within `requestTimeout` of real
  time. Otherwise `start()` throws `timedOut("replay")`.
- A `stop()` that came while the replay was awaited stands: `start()` throws `notRunning`
  and nothing is folded.
- `replay()` returning nil is a fresh launch: the handshake above runs.
- The live stream is read only after the last record is folded. The fold has no suspension,
  so no call and no live line comes between two records.

**The fold.** Records, gaps and drops are walked in sequence order. A record whose number is
not above the last folded one is skipped, so a record handed over twice has no second effect.

| In the replay | What the session does |
|---|---|
| an `in` record | handles the line as a live one, with the record's `at` as its time |
| an `out` control request (`octopod_<n>`) | never uses that id again (`ControlCorrelator.reserve`). The first `initialize` among them is the handshake's request |
| an `out` `cancel_async_message` request | remembers the message it names, when it is one of this session's. When the answer says `cancelled: true`, the message is `inputState(.dropped)`, as `cancelInput` reports it. The answer may be further on in the journal or come live after the restore |
| an `out` `user` line | its `uuid` is one of this session's messages, so its echo and its `command_lifecycle` are shown. A clear command that starts a turn is noted as `send` notes it, so the first init may name a new conversation |
| an `out` control response | the request with that id has its answer: it is no longer open in the session or the mapper, it owes no refusal, and its id is among `answeredRequests` |
| any other `out` line | counted (`replay-unread`), nothing else |
| a gap | nothing is shown (below) |
| a drop (`JournalDrop`) | `notice(.oversizedLine)` at its place, as for a live line that was too long |
| an exit | the session ends: every open request is withdrawn, a running turn ends `interrupted`, `exited` is the last event |

The `initialize` reply in the journal goes through the same checks as a live one (version,
subscription, mode), and every `system/init` through the same checks too. A journal that
fails one makes the fold throw. The fold itself stops nothing; what `start()` then does is
under "What `start()` throws" below.

`out` records are read with `ClaudeInbound.decode`, the decoder of the process's own lines:
ids are bounded and checked the same way. They are untrusted like every record, because the
journal is a file. An `out` record can only close a request, reserve an id or name a message
to cancel. It never opens a request and is never written anywhere, whatever it says.

**Nothing is written while folding.** No `initialize`, no message, no answer.

**Requests this host cannot show.** Some requests of the CLI's never become a card: a
subtype Octopod does not handle, a second request under an id that is open, one past 256
open. A live session refuses each at once, so the CLI does not wait on it. A fold keeps the
refusal instead (`owed`), and drops it when the journal holds an answer to that id further
on. After the fold, `start()` writes what is still owed, in the order the requests came
(`settle`). This is not an answer on the user's behalf: no host will ever have a card for
such a request, and the line is a deny, a decline or an error, never an allow.

- A fold keeps at most 128 owed refusals (`maxOwedRefusals`). A request past that gets no
  answer from this host. The session emits `notice(.warning("unanswerable-request"))` once
  and goes on: many unanswered requests in a journal do not mean the process stopped reading
  its input, so they never end the session.
- A request asked twice under one id in the journal is owed one refusal.

**Approvals.** A request that is open at the end of the fold is emitted once, as the
`approval` event the first host got, and waits for `answer`. The restore answers none. The
same rules apply to the answer as before the restart (open, shown in full, fits the
request).

- `openRequests` lists the requests that wait, oldest first.
- `answeredRequests` lists the ids that have their answer, by this session or in the
  journal: the most recent 1 024. An engine that restored a session resolves its stored
  decisions with it.
- **For the engine (I6): both refusals mean "closed".** After a cut, the records of a
  request that was answered before it are gone, and a later host no longer knows the id:
  `answer` then throws `refused("unknown request")`, where a host that still has the
  records throws `refused("already answered")`. Neither wrote anything, and in both cases
  the stored decision is settled: the request is not open and must not be shown again.
- `answer` for an id that has its answer throws `refused("already answered")` and writes
  nothing. For an id that was never asked or was withdrawn it throws
  `refused("unknown request")`. When the CLI uses an answered id for a new request, that
  request is open and the id is no longer among the answered ones.

**Gaps.** A gap is a range of numbers the journal no longer holds: a checkpoint cut them
(the session was at rest then), or they were streamed pieces that the ring dropped (the
complete `assistant` line repeats them). Nothing is shown for a gap. `TransportReplay` does
not say why a range is gone, so the session treats every gap the same way:

- The first `system/init` may be in it. The next init is then not compared with the
  launched conversation; the host that read the first one did that. The API-key and bypass
  checks still apply to every init.
- A streamed piece that names no message is dropped until the next `message_start`
  (`ClaudeEventMapper.skipped`), so it cannot be added to an earlier message.
- The answer to a cancel may be in it, so no remembered cancel is waited for any more.
- A request of Octopod's may be in it. The next request id is above the highest number the
  replay names, because every request took a number of the journal.

Item ids do not depend on what came before a line, so a row made after a gap has the id it
has in a session that read every line.

**Incomplete history.** A drop is a line whose content is gone for good, and so are the
lines an exit counts in `lost`. The session emits `notice(.warning("history-incomplete"))`
once: after the first drop, or else before the events of an exit that lost lines. A live
session does the same at the same places, so the same lines give the same events either
way. A replay without drops and with `lost` 0 never raises it.

**What `start()` throws after a fold**, in this order: what stopped the session while
folding (`apiKeyInUse`, `refused("bypass not launched")`,
`handshakeFailed("conversation mismatch")`); why the journaled `initialize` reply is not
accepted; `handshakeFailed("journal has no handshake")` when the replay holds no accepted
reply.

**A process that was already running is stopped for two failures only**
(`ClaudeSession.mustStop`): `apiKeyInUse`, and `refused("bypass not launched")`. An API key
would be billed and bypass allows everything, so such a process must not run. The transport
is stopped, and its stream is read to the end, so `exited` is one that was seen. For every
other failure the session lets go (`detach`, below): the transport is not stopped, the
events end without `exited`, and the process runs on. That this host cannot restore a
session is no reason to end a turn that may be running. A process this `start()` launched
itself is stopped after any failure, as before.

A replay that ends in an exit and has its handshake does not throw: the session is dead, `send` throws `notRunning`,
and the events end with `exited`.

**A journal nobody is attached to.** `restore(from:)` folds a replay into a session that was
never started, and ends it. It is for a journal read from disk.

- The events say what the session was when the journal stopped. With an exit in the
  journal, `exited` is the last one, and what was open is withdrawn. Without one, nothing
  was seen to end: the events end with `notice(.warning("broker-lost"))`, there is no
  `exited`, and nothing is withdrawn.
- The transport is never touched: nothing is started, written or stopped, and no owed
  refusal is written.
- A session that was started or restored before throws `refused("already started")` and
  changes nothing. A fold that throws ends the session too.

**Bounds.** All events of a replay are queued at once, without waiting for the consumer,
because nothing reads `events` before `start()` returns. Their number is bounded by what the
broker keeps of a journal (64 MiB of essential records and an 8 MiB ring; a checkpoint at
each turn end keeps it far below that).

**For the broker.** `ClaudeLaunch+Broker.swift` holds what the host tells a session's broker:

- `ClaudeLaunch.ephemeralPrefixes` is `{"type":"stream_event"`: the lines the broker may
  drop first.
- `ClaudeLaunch.isCheckpoint(_:openApprovals:)` is true for a `turnEnded` event, whatever
  its outcome, when no request is open (`openApprovals == 0`).
- `ClaudeSession.mayCheckpoint` is the session's own word, at the moment it is asked. It is
  false while a turn runs, a request is open, the CLI holds a message it has not started
  on, a message was written whose turn has not begun or that the process has not named yet
  (its echo or its `command_lifecycle`; waited for until two turns have ended), or a
  refusal is owed or still being written. Cut then, a restore would not know a message's
  id or a request's answer.

The host cuts the journal with `ClaudeSession.checkpoint()` (next section), after an event
passed `isCheckpoint` and it stored that event.

### Under a broker

`ClaudeSession+Durable.swift`. When the transport is a `DurableTransport`
(`Sources/MCHost/Drive/DurableTransport.swift`), the process runs under a broker and
outlives the host. The session then behaves differently in five ways.

**Writes carry an id.** Every line goes out with `write(_:id:)`, never `write(_:)`. The
broker applies an id once, so a write that is repeated is never doubled.

| Line | Write id |
|---|---|
| a `user` message | the message's `clientId` |
| the answer to a request of the CLI's (allow, deny, form result, refusal) | a UUID made from the request's id and a digest (SHA-256) of the request's line |
| a control request of Octopod's | a UUID made from its request id (`octopod_<n>`), which no restore uses again |

The made ids are a SHA-256 of the parts, in the form of a version 5 UUID
(`ClaudeSession.derivedId`). So a host that answers a request, crashes, and answers it again
after a restore writes the same id, and the process gets one answer. The request's line is
the same bytes live and in the journal. A later request that uses an id again is another
line, so its answer has another id and is not taken for the first one's. (A request that
repeats an earlier one byte for byte under the same id would share it.)

**An answer that may have landed stands.** When the write of an answer ends in
`timedOut("write")` or `notRunning`, the broker may have journaled it. The session keeps
that answer for the request (`pendingAnswers`). The same answer can be given again: it goes
out under the same id and closes the request. Any other answer to that request throws
`refused("answer pending")` and writes nothing, so a process can never get a "yes" and a
"no" to one request. A refused write (nothing reached the process) keeps nothing, and a
request the CLI withdraws or asks anew takes its pending answer with it.

**A control request's deadline** counts from the moment its line was written, because the
write has the transport's own, longer deadline.

**A flood of requests** (more than 256 refusals waiting) does not stop the process, which
is not this host's to stop for it: the session emits `notice(.warning("unresponsive"))`,
tries no further write, and detaches.

**The transport's deadline is the deadline.** The transport reconnects and waits out a busy
broker (up to 30 s) by itself. The session's `writeTimeout` does not apply, and a late write
never ends the session or stops the process.

| The transport's write fails with | The call throws | The session |
|---|---|---|
| `ETIMEDOUT` | nothing yet: the line is written again under the same id, 3 times in all (`durableWriteTries`); then `timedOut("write")` | goes on |
| `EALREADY` (the same id still waits) | `timedOut("write")` | goes on |
| `ENOSPC`, `EDQUOT`, `EPIPE`, `EAGAIN` | `refused("disk full")`, `refused("journal full")`, `refused("input closed")`, `refused("not reading")` | goes on; nothing reached the process |
| any other `writeFailed` | `refused("write failed")` | goes on |
| `lineTooLong` | `refused("line too long")` | goes on |
| `notRunning` | `notRunning` | whether the line was journaled is not known; a caller that repeats the call repeats the id |

For `send`, a message whose write ended in `timedOut("write")` or `notRunning` stays one of
the session's, because it may still land. After a refusal it does not.

**An end of the stream without `exited` is not an exit.** The session reads `failure()`
first.

- With a failure set, the broker was lost. The session emits
  `notice(.warning("broker-lost"))` and its events end there, without `exited`. Every later
  call throws `notRunning`. Nothing is withdrawn: a request that was open is still open in
  the process. The host scans; it never starts a second agent for the session by itself.
- With none, the host let go itself (`detach`), and the events just end.
- `exited` on the stream is an exit, with one exception. When the broker is gone
  (`failure()` is `.gone`), the transport ends the stream with the journal's exit, or, when
  the journal holds none, with a crash that names no status, no signal and no output. Only
  that one is not an exit: nothing was seen to end, so the session treats it as a lost
  broker (`broker-lost`, no `exited`, nothing withdrawn). A crash the journal recorded is
  a real exit: `exited`, and what was open is withdrawn. In a replay the two cannot be
  mixed up: its `exit` is the journal's own, and a replay without one from a broker that is
  gone ends as a lost broker.
- `brokerFailure()` gives the host the transport's `failure()`. After `broker-lost` the
  host reads it, scans, and reaps the process by identity before it starts anything.
- What `transport.stop` returns is no proof of an exit. `stop()` returns the exit that was
  seen on the stream. When none was (the broker did not answer the stop), the session ends
  as for a lost broker, and `stop()` returns a crash value that stands for "not known". A
  stream that nobody had read yet (a `stop()` during the attach) is read to its end first,
  without handling its lines, so the exit is still one that was seen.

**`detach()`** ends the session and leaves the process running: for an app that quits or
is updated. It calls the transport's `detach()`, fails every waiting call with
`notRunning`, and ends the events without `exited`. Nothing is interrupted, answered or
withdrawn. It is safe to call at any time and more than once; after it `stop()` stops
nothing. A consumer that stops reading `events` detaches too, where a process of the host's
own would be stopped. Over a transport that is not a broker's, `detach()` is `stop()`: such
a process cannot outlive the host.

**The session owns the pin and knows where the journal may be cut.**

- **Pin.** After a live handshake the session calls `pin(through: position())`. After a
  restore it calls `pin(through:)` with the number of the record that held the accepted
  `initialize` reply, whatever an earlier host got to. A fork's handshake ends at its first
  `system/init`, which names its conversation: live, the session pins again there; restored,
  it pins through that record.
- **After each line.** When a line was handled and the next is not asked for yet, the
  transport's `position()` is exactly that line. The session asks for it only when
  something needs it (`afterLine`): a request the line asked gets its place in the journal;
  a session at rest (`mayCheckpoint`) notes the place as a `RestPoint`; a live gap the
  reader is now past is handled; a full journal is cut again. A restore knows the numbers
  from the records, and notes the replay's last number when it ends at rest.
- **`checkpoint()`** cuts the journal at the last place of rest
  (`checkpoint(through:)`) and returns true. It returns false, and cuts nothing:
  - when there is no new place, or the session does not run;
  - while a refusal is owed, or a written message has not been named by the process;
  - while the consumer has not taken every event up to that place (the host calls it after
    it stored what it took, and a crash before that must still find the lines);
  - when the transport is not a broker's.
- **A full journal is a state, not an event.** The session listens to `degradation`.
  `journalFull` holds until the broker says otherwise: a recovery, or the nil every welcome
  begins with. While it holds, the broker reads the process no more until the journal is
  cut, so the session cuts at once, again after every line it handles, and again when a
  request got its answer (an answer, a written refusal, a withdrawal), so a paused process
  is not left paused behind a request that has since closed (`relieve`):
  1. at the last place of rest, when that is new;
  2. then behind the reader, in the middle of a turn, but never at or past a request
     that still needs its answer: an open one, or one that is owed a refusal. The reading
     task cuts at the line it just handled. Any other caller cuts one before the
     transport's `position()`: the reader's last line may still be in hand, and may be a
     request whose place is not noted yet.
  A reader that lags is cut only as far as it read. A cut inside a turn means a restore
  would not show all of that turn: the first such cut emits
  `notice(.warning("journal-cut"))`. A cut at a place of rest tells nothing. Other
  degradations (`diskFull`) are not the session's to mend.
- **Every report of the broker's is told to the host** as `notice(.paused(SessionPause?))`
  (`tellPause`, before the journal is handled): `diskFull` and `unknown` pause the session
  for the user, `journalFull` and nil do not. It is told after every report, changed or
  not, and never once the session no longer runs. The Codex driver does the same
  (`CodexSession+Durable.swift`).
- **Live gaps.** The session reads `gaps`. A range at or before the replay's end was
  folded already. A later one is kept (64 at most) until the reader is past it, and is then
  treated as a replay's gap: nothing is shown, a streamed piece that names no message
  belongs to none until the next `message_start`, and `history-incomplete` is not raised.

**`DurableSession`** (`Sources/MCHost/Drive/DurableSession.swift`) is how a host reaches
`detach()`, `checkpoint()`, `brokerFailure()`, `openRequests` and `answeredRequests`
without knowing the driver.
`ClaudeSession` conforms. With no broker they are `stop()`, false and nil.

### Stop

`stop()` runs one shutdown, whoever calls it and however often; later callers get the same
exit. Under a broker, the exit is the one seen on the stream, and `detach()` shares the
one shutdown ([Under a broker](#under-a-broker)).

1. It lifts the event queue's hold on reading, so the end of the turn is read even when the
   consumer is behind.
2. If a turn runs, it sends `interrupt` from a task of its own and waits until the turn
   ends: at most `stopWait` (5 s) on the injected clock and in real time, whichever is over
   first. Neither the interrupt's write nor its answer is waited for.
3. It calls `transport.stop(grace: 5 s)` once. That also releases a write the process was
   not reading.
4. It waits for the reading task to deliver `exited`, and returns the exit with its stderr
   tail cleaned and the transport's count of lost lines (`AgentExit.lost`).

A session stopped before `start()` emits `exited` and can no longer be started.

### Tests

`Tests/MCHostTests/Claude/`: `ClaudeDurableTests` (a session under a broker, against
`DurableDouble` in `ClaudeDurableHarness.swift`), `ClaudeSessionTests` (handshake, the init checks, messages,
settings, the environment), `ClaudeCommandsTests` (typed commands, MCP, panels, refusals),
`ClaudeRewindTests`, `ClaudeSessionFilesTests` (file search, the command list, images,
history), `ClaudeCatalogTests`, `ClaudeRepliesTests`, `ClaudeAttachmentsTests`,
`ClaudeHistoryTests` (each with a home and a project folder under the temporary directory), `ClaudeSessionApprovalTests`, `ClaudeSessionLifecycleTests` (stop,
crash, deadlines, hostile output), `ControlCorrelatorTests`, with `ClaudeSessionHarness.swift`.
`ClaudeDurableJournalTests` covers the journal (rest, cuts, a full journal, live gaps), and
`ClaudeBrokerRoundTripTests` runs the session over the real `BrokerTransport` and an
in-process broker with a `/bin/sh` agent (`RoundTrip`): launch, handshake and pin; a
detach and re-attach with an open approval that the agent gets answered once; a repeated
answer; a cut at rest; a stop that gives `exited`.
`ClaudeRestoreTests` and `ClaudeRestoreEdgeTests` cover the restore, with
`ClaudeRestoreHarness.swift`: a `ReplayedTransport` (a replay, then lines the test writes by
hand) and the `journal-*.journal` fixtures in `Fixtures/agentscript/claude/`, which are in the
journal's own file format and are read with `JournalFileScan`. One test feeds each fixture
twice, as a replay and as live lines with the calls of its `out` records, and compares the
events.
`Tests/MCHostTests/Drive/AgentEventQueueTests.swift` covers the queue. Every test runs
against `ScriptedTransport`: the fixtures in `Fixtures/agentscript/claude/` or a script
written in the test. Deadlines use a clock the test moves by hand.

## Subprocess transport

`SubprocessTransport` (`Sources/MCHost/Drive/Transport/`) is the only transport that starts a
real process. The session broker will run the agents through it.

| File | What it holds |
|---|---|
| `SubprocessTransport.swift` | the transport: start, write, close input, stop, identity |
| `Spawn.swift` | the system calls: `posix_spawn`, pipes, waiting, reading, the kernel start time |
| `BoundedLineReader.swift` | cuts stdout into lines with a size limit |
| `LineQueue.swift` | the bounded queue between the reading thread and the driver |
| `AgentEnvironment.swift` | builds the environment an agent gets |

### Starting

`Spawn.process` calls `posix_spawn` with the executable's path and an argument array. It never
runs a shell.

- The child leads a new process group (`POSIX_SPAWN_SETPGROUP`, group 0), so `pgid == pid`.
- `POSIX_SPAWN_CLOEXEC_DEFAULT` closes every descriptor of the host in the child. Only the three
  pipes remain, as descriptors 0, 1 and 2.
- The child's environment is `TransportSpec.environment` and nothing else. Its working
  directory is set with `posix_spawn_file_actions_addchdir`.
- No signal is ignored or blocked in the child because the host ignores or blocks it.
- The host's end of stdin is set to fail with `EPIPE` instead of raising `SIGPIPE`, and not to
  block. If that cannot be set, the start fails before anything is spawned.
- `start()` throws `notExecutable` when the path is not a regular file the user may execute.
  It throws `spawnFailed(errno:)` when the spawn fails, and with `EINVAL` when an argument, the
  environment or the folder holds a NUL byte, or a variable's name is empty or holds `=`.
- A transport starts once. A second `start()`, or a `start()` after a failed one, throws
  `notRunning`.

### Reading

Three threads serve a running process: one reads stdout, one reads stderr and one waits for
the exit.

- **Lines.** `BoundedLineReader` passes each line on as `Data`, without its newline and without
  decoding it. A line over `maxLineBytes` (8 MiB) is dropped up to its newline and reported as
  `oversizedLine(bytes:)`. A line that never ends costs a counter, not memory. Bytes after the
  last newline arrive as a last line when the output ends.
- **Back-pressure.** `LineQueue` holds at most `maxQueuedLines` (1 024) lines or
  `maxQueuedBytes` (32 MiB). When it is full the stdout thread blocks, the pipe fills and the
  agent's own writes block. One line always fits an empty queue.
- **The stream** from `start()` is the only reader. When the task that reads it is cancelled,
  or the stream is dropped (read or not), the queue drops what it holds and everything that
  follows. The agent is then never held back by lines nobody reads. Neither ends the agent:
  see "Ending".
- **What a running process holds:** three threads, four descriptors (stdin, stdout, stderr and
  the exit signal) and the transport itself. They are freed when the process has exited and
  its output was read, discarded or dropped with the stream.
- **stderr** is kept as a tail of `stderrTailBytes` (16 KiB). At the exit it is decoded
  leniently, passed through `LogRedaction` and returned in `AgentExit.stderrTail`. When stderr
  was longer than the tail, the tail starts inside a line, and half a key or token is not
  recognised as a secret. That first partial line is left out. A tail without a newline is
  left out whole.

### Writing

`write(_:)` writes one line and adds the newline. Writes run in order on a queue of their own.

| Case | Result |
|---|---|
| The line is longer than `maxLineBytes` | throws `lineTooLong(bytes:)` |
| The line holds a newline | throws `writeFailed(errno: EINVAL)` |
| Not started, exited, or stdin already closed | throws `notRunning` |
| The agent closed its stdin and runs on | throws `writeFailed(errno: EPIPE)`, after waiting 500 ms to see whether it exited |
| The pipe is closed because the agent exited | throws `notRunning` |
| The pipe is full | waits until the agent reads, or throws `notRunning` when it exits first |

`closeInput()` closes stdin after the writes made before it.

### Ending

When the process exits, by itself or after `stop`:

1. The waiting thread sees the exit without collecting the process (`waitid` with `WNOWAIT`).
   The process is still a zombie, so its group id cannot belong to another process.
2. It sends `SIGKILL` to the group, then collects the process.
3. Each reading thread reads what is already in its pipe, at most 1 MiB, and stops. A
   descendant that left the group and still holds a pipe cannot keep the stream open.
4. `exited(AgentExit)` is the last event of the stream.

`AgentExit.reason` is `requested` when `stop` was called before the exit, `endOfStream` when
the process returned an exit status, and `crashed` when a signal ended it or its status could
not be read.

`stop(grace:)` closes stdin and waits `grace`. If the process still runs, it sends `SIGTERM`
and waits `grace` again, then sends `SIGKILL` every `grace` until the exit. Each signal goes to
the group and to the process itself, because an agent may have left its group. Each wait is at
least 10 ms. It never signals a process or group that was already collected. On a process that
already exited it returns the recorded exit.

**Whoever starts a transport stops it.** A process ends by itself or through `stop(grace:)`.
A driver whose task is cancelled, or that gives up on the stream, must still call `stop`.

### Identity

`identity()` returns the pid, the group id and the time the kernel started the process
(`Spawn.startTime(of:)`, from `proc_pidinfo`). The transport's `clock` is used only when the
kernel has no start time. It returns nil before the start and after the exit.

### Environment

`AgentEnvironment.scrubbed(_:path:)` removes every variable whose name starts with `CLAUDE`,
`ANTHROPIC` or `MC_`, and `OPENAI_API_KEY`, `CODEX_API_KEY` and `CODEX_HOME`. One name is kept
although its prefix matches: `CLAUDE_CONFIG_DIR`, so a session reads the same Claude files as
`claude` in the user's terminal. `CLAUDECODE` and every `CLAUDE_CODE_*` go. It sets `PATH`
to the given login-shell path when there is one. The transport does not call it: whoever
builds the `TransportSpec` does.

### Tests

- `Tests/MCHostTests/Drive/SubprocessTransportTests.swift` runs throwaway `/bin/sh` scripts
  from a temp folder through the transport, and covers each system-call failure path alone.
- `Tests/MCHostTests/Drive/BoundedLineReaderTests.swift` covers the line reader and `LineQueue`.
- `Tests/MCHostTests/Drive/AgentEnvironmentTests.swift` covers the scrubbing.

## Codex wire layer

This part is in `Sources/MCHost/Agents/Codex/AppServer/`. It covers JSON-RPC, the subset of the
app-server schema Octopod uses, the closed list of requests it can send, and the launch line
with its per-mode policy. An untrusted folder is always read-only. The user's hooks are on by
default. The part also holds the `0.172` version gate, and `CodexEventMapper`, which turns
app-server's messages into `AgentEvent`s. The details are in
[codex-app-server.md](codex-app-server.md).

## Codex session driver

`CodexSession` (`Sources/MCHost/Agents/Codex/AppServer/CodexSession.swift` and its
extensions) is the `AgentSession` for Codex. It is tested alone against scripted transports;
the engine does not start one yet.

- **Handshake:** `initialize`, `initialized`, `account/read`, `config/read` (only when the
  launch spec says the folder is trusted), `thread/start` or `thread/resume`, then the
  optional reads. It stops the process when the Codex minor is not `0.172`, when the account
  is not the ChatGPT subscription (`apiKeyInUse`), or when the thread is not the one asked for.
- **Folder trust:** a folder is loaded writable only when `AgentLaunchSpec.folderTrusted` is
  true and Codex's `config/read` shows a `trusted` entry for the folder itself in the
  user's own config layer (`CodexTrust.recordsTrust`). Otherwise the thread and every turn are read-only and ask
  before everything, and bypass is refused with `refused(CodexSession.untrustedFolder)`
  before `thread/start` or `thread/resume`. A session's own worktree is a folder of its own:
  Codex trusts it only once it has its own entry, so bypass in a new worktree is refused.
  New session checks the trust first and offers **Trust this folder in Codex** (see
  [Start outcomes and folder trust](#start-outcomes-and-folder-trust)).
- **Turns:** `send` is `turn/start`, or `turn/steer` while a turn runs. Every turn carries
  its whole policy.
- **Answers:** only for a request that is open, once, never an allow on an error path. A
  request whose answer could not be written is shown again.
- **Bounds:** every request has a deadline on the injected clock, every write and `stop()`
  are bounded in real time, and events wait in the shared `AgentEventQueue`, which holds
  the reading back. A process that stops reading its input ends the session.
- **Restore:** over a transport that attached to a running process (`ReplayingTransport`),
  `start()` folds the journal instead of shaking hands. The handshake, the folder's
  trust, the policy that runs, the running turn, the queue and the open requests come from
  the journal. After the fold it may send refusals that are owed, reads of lists, and what
  holds the process to the spec's policy; never a message or an allow. A
  dropped line or lost lines emit `notice(.warning("history-incomplete"))`. A restore
  that fails lets go of the process; only an API key or a sandbox Octopod never asks for
  stops it.
- **Under a broker** (`DurableTransport`): every write carries a stable id, `detach()` ends
  the session and leaves the process running, a stream that ends without `exited` is not an
  exit (`broker-lost` when the broker was lost), the session pins its handshake and
  `checkpoint()` cuts the journal at a rest point.
- **Commands:** `perform` runs the native commands of spec §9.2 through `CodexMethod`
  (`CodexCommands.swift`). What Codex has no request for throws `unsupported(<name>)`, and
  an answer that cannot be read throws `refused("unreadable answer")`.
  `CodexParity.needsPresence` names the commands the engine must have a presence proof for.
- **Catalog:** `CodexCatalog` builds it from `CodexParity.commands` and app-server's lists.
  A skill is never listed under a built-in's name.
- **Messages:** `/init` is sent as Codex's own prompt, a typed or mentioned skill as a
  `skill` part. Any other built-in typed as `/name` is refused: the palette is the way to
  it. Files and images are checked on disk (no symlink followed, under the folder's real
  path) before their paths are sent. A message for the next turn goes to the thread's queue.
- **History:** `history()` pages `thread/turns/list`, bounded in pages and rows.
- **Sign-in:** `CodexLogin` runs `account/login/start` on a short-lived app-server with no
  thread, and stops it when the sign-in ends or times out.
- **Not yet:** a fork at launch throws `unsupported`.

The details are in [codex-app-server.md](codex-app-server.md#session-driver), and for a
restore in [codex-app-server.md](codex-app-server.md#restore).

## Approval broker

`HostEngine` does not call the broker yet. Until it does, approvals run through the hook path
described in `rules-and-decisions.md`.

The broker decides what happens to a request a structured agent sends before it goes on
(`ApprovalRequest`, see Driver contracts above). It is three pure value types in
`Sources/MCHost/Drive/`. None of them touches the store, the clock or a session, and none
writes anything. They do read the file system: the rules engine and the card of an edit tool
resolve paths and links, and `cwdInside` resolves the checkout.

| File | Types | Job |
|---|---|---|
| `ApprovalBroker.swift` | `ApprovalBroker`, `ApprovalDisposition`, `DecisionDraft` | Answer a request at once or ask the user; say what a resolved decision sends back |
| `PendingApprovals.swift` | `PendingApprovals` | Hold the requests the live agents wait on |
| `FormSchema.swift` | `FormSchema` | Read an MCP form's schema; check a filled-in form |

The rule that binds all three: nothing produces an allow that the rules engine or the user did
not give. Anything unreadable, unknown or ill-fitting is asked, denied, or left unanswered (the
agent then waits until its turn ends).

### When a request arrives: `ApprovalBroker.dispose`

`dispose(_:session:checkout:rules:)` returns an `ApprovalDisposition`:

- `.answer(answer, rule:)`: decided now. The engine records it in "Decided for you" under `rule`.
- `.ask(DecisionDraft)`: pending for the user. The draft holds the parts of a `DecisionRecord`
  the broker decides. The engine adds the ids and dates.

| Request | Disposition |
|---|---|
| A tool the rules allow (`RuleEngine.evaluate`) | `.answer(.allow(scope: .once, switchMode: nil), rule:)` with the engine's own rule name, for example `read-only-tool` |
| A tool the rules escalate | `.ask`, `ruleReason` is the escalate rule (`git push`) |
| A tool no rule covers | `.ask`, `ruleReason` is `HostEngine.undecidedReason` |
| A request with `alwaysEscalate` (Codex asking for more permissions, every Codex MCP tool call) | `.ask`, `ruleReason` is `ApprovalBroker.escalationReason`. The rules are not consulted, in any mode |
| A request the user already decided, asked again because the answer was lost (`mustAsk`) | `.ask` even where a rule would now allow it, `ruleReason` is `ApprovalBroker.reaskedReason` |
| A question | `.ask` with `question` set, in every mode |
| A plan | `.ask` with `plan` set, in every mode |
| A form (`elicitation` with a `FormPrompt`) | `.ask` with `form` set, in every mode |
| An elicitation without a form (its schema was not flat) | `.answer(.form(accepted: false, values: [:]), rule: "form not supported")`: declined |
| Anything that cannot be shown in full | `.ask` with `denyOnly` |

Details that matter:

- **The mode never widens the rules.** `acceptEdits`, `plan` and `bypass` change what the
  agent asks, not what Octopod allows. The broker reads no mode. A Codex session in `bypass`
  still asks about each MCP tool call, and that call reaches the user.
- **Order of the tool checks:** unreadable, then a Bash call that asks to run outside the
  sandbox (`Headline.disablesSandbox`, reason "asks to run outside the sandbox"), then
  `alwaysEscalate`, then the rules. The sandbox comes first so its card
  says so even when the driver also marked the request always-escalate. Each of the first three is asked even when a
  rule would allow it.
- **What a Bash card shows.** `Headline.detail` gives the command as its text and, apart
  from it, `notes`: one for each member that changes how it runs, in Octopod's own words
  (`in background`, `timeout 600 s` or `timeout 1500 ms`, `sandbox disabled`). The broker
  passes them on (`Shown.notes`, `DecisionDraft.notes`) for `DecisionRecord.notes`. They are
  never part of the command's text, so nothing a command says can pass for one: the command
  `make  · in background` and the command `make` run in the background have different
  records.
  - An allow needs the record's notes to equal the live request's (`ApprovalBroker.answer`).
  - The phone's command hash covers the notes (`PhoneToken.commandHash(of:notes:)`), and a
    record with notes is never approved from the phone (`PhoneScope.mayApprove`).
  - The presence proof's approve statement signs the notes with the detail
    (`PresenceStatement.approve`), the same way.
  - The system notification offers no Approve for a record with notes
    (`NotificationRouter.approvableCommand`): it would not show them.
  - The client draws them as chips under the command (`DecisionNotesRow`, on the inbox card
    and the card in the session). The menu bar does not draw them, so it offers no Approve
    for such a card. Notes the client cannot show exactly as sent (more than 8, longer than
    64 characters, changed by cleaning) make the card unapprovable.
  - They are stored with the record (`decision_cards`, [store.md](store.md)).
- **"For this session".** The drivers say what an allow for the session would add
  (`ApprovalRequest.sessionRule`): Claude's session-scoped `addRules` suggestions as
  `Tool(content)` (`ClaudeOutbound.sessionRule`), Codex's `acceptForSession` as "this exact
  command, without asking again". `ApprovalBroker.sessionNote` turns it into one more note,
  `for the session: <rule>`, so the card shows the exact rule text and the record, the
  phone's hash and the presence statement cover it.
  - It is offered only for a request no rule of Octopod's covers (`undecided`). A request the
    rules escalate, one that asks for more permissions and one that is deny-only never offer it.
  - It is not offered when the rule text is missing, hides something (`hidesText`), is
    changed by cleaning, or is longer than a card draws (`maxSessionRule`, 47 characters).
    Claude's is also not offered when a suggestion that would go back cannot be said
    exactly: it does not allow, has no rules or more than 8, or has a member besides
    `type`, `destination`, `behavior` and `rules` (`toolName`, `ruleContent`).
  - `ApprovalBroker.matches` holds a record to it: a record that offered the session must
    carry exactly the note the live request reads as.
  - From a laptop it needs a presence proof ([presence-and-phone.md](presence-and-phone.md)).
- **Hidden text.** `ApprovalBroker.hidesText` is true for a text with a control character
  other than a line break or a tab. Cleaning drops a complete escape sequence together with
  the text inside it and does not report a cut. A plan, a question (any string of its raw
  input) and an MCP server's name or message with one are deny-only: both drivers mark them
  unreadable, and `shown` checks again.
- **Deny only.** One function, `ApprovalBroker.shown(_:)`, computes from the request alone the
  tool name and detail of its card and whether it can be read in full. `dispose` builds the
  draft from it, and `answer` computes it again from the live request. A request is deny-only
  when:
  - the driver marked it unreadable (`ApprovalRequest.readable == false`);
  - the tool name is empty, longer than `ApprovalBroker.maxToolName` or changed by
    `TextSanitizer.plain` (a name with hidden characters would be shown as another tool than
    the one that runs);
  - the detail or the plan was cut to `Headline.maxDetailBytes`;
  - a Bash input the card cannot show truly (`Headline.showsWholeInput`): a member outside
    the known five; a flag or a timeout whose value is not of its kind (the note then says
    `<member>: unreadable`); or a command that carries notes and itself holds a middle dot
    or a bullet (`Headline.noteMarkers`), which a card could draw like the mark of a note.
    A command without notes may hold those characters;
  - a question could not be parsed;
  - a form is not one `FormSchema.prompt` could have made (`isShownInFull`), or its message
    or page differ from the request's own (`carries`).
- **Session scope.** `DecisionDraft.offersSessionScope` is true only for a tool the agent
  offered it for, that is shown in full and is not always-escalate.
- **Working directory.** `ApprovalRequest.cwd` reaches the rules only when it is absolute.
- **Rule allows are once.** A rule's allow never carries session scope or a mode switch.

### When a decision is resolved: `ApprovalBroker.answer`

`answer(for:request:scope:form:switchMode:)` takes the resolved `DecisionRecord`, the live
request from `PendingApprovals.take`, and what the client asked for. It returns the
`ApprovalAnswer` to send, or `nil` when nothing may be sent.

| Record | Request | Answer |
|---|---|---|
| pending or expired | any | `nil` |
| denied | tool, plan | `.deny(message: record.reason)` |
| denied | question | `.skipQuestion` |
| denied | elicitation | `.form(accepted: false, values: [:])` |
| allowed, but the request is deny-only (judged again by `shown`; `record.detailTruncated` is not trusted) | any | `nil` |
| allowed, but `record.toolName` or `record.detail` differ from what `shown` gives for the request | any | `nil` |
| allowed with `decidedBy` `nil` or `.rule` | any | `nil`. A rule's allow is the answer `dispose` returned and is sent as that, never through a record |
| allowed by the phone, request is always-escalate | any | `nil` |
| allowed by the user or the phone | tool | `.allow`. The scope is `.session` only when the user at the laptop chose it, the agent offered it and the request is not always-escalate; otherwise `.once`. `switchMode` is always `nil` |
| allowed by the user | question | `.answers`, only when `record.question.answers` fit the question the agent asked (`QuestionPrompt.validated`); otherwise `nil`. An approve without answers answers nothing |
| allowed by the user | plan | `.allow(scope: .once, switchMode:)`. The mode is kept only when it is `rules` or `acceptEdits`; `bypass` and `plan` are dropped and the plan is still approved |
| allowed by the user | elicitation | `.form(accepted: true, values:)`, only when the values fit the form (`FormSchema.validated`); otherwise `nil` |
| allowed by the phone | question, plan, elicitation | `nil` |

The engine must store `DecisionDraft.toolName` and `DecisionDraft.detail` unchanged in the
record: `answer` compares them with the live request, so a record of another request (for
example after an agent reused a request id) allows nothing.

A deny is always possible, also for a request that could not be shown.

### The requests in flight: `PendingApprovals`

`HostEngine` will own one `PendingApprovals`. It maps a decision id to the live request and
its session, and a session's request id back to the decision.

- `add(_:decision:sessionId:)` remembers a request and returns `PendingApprovals.Added`:
  - `.kept`: held as a new pending decision.
  - `.replaced(decision)`: held; the agent reused a request id that was still pending, and the
    earlier decision was removed. The caller expires it: what the user read under it must not
    be answered into the new request.
  - `.alreadyHeld`: not held. A decision id is never rebound to another request.
  - `.full`: not held. The session already has `PendingApprovals.maxPerSession` (64) pending.
  - `.invalid`: not held. The request id is empty or longer than 128 bytes, or the session
    id is empty.
  After `.alreadyHeld`, `.full` or `.invalid` the request must not be shown as decidable; the engine denies
  it or leaves it unanswered.
- `holds(_:sessionId:)` says whether a request id of a session is pending. The engine checks
  it before sending an immediate answer (a rule's allow), so nothing answers an id the user
  is being asked about.
- `take(decision:)` removes and returns the request. This is what makes an answer go out once.
  A second `take`, or one after a cancel, returns `nil` ("unknown decision").
- `cancel(_:sessionId:)` removes one request the agent withdrew and returns its decision.
  It only reaches the session named.
- `cancelAll(sessionId:)` removes every request of a session (turn ended, process ended) and
  returns the decisions, oldest first.
- `cwdInside(decision:checkout:)` is the phone's first condition for an approve: the request's
  working directory is the checkout or below it. The checkout is resolved with `realpath`
  first. The working directory must be absolute and have no `.` or `..` part, and
  `PathGuard.staysInside` refuses a symlink that leads out. It may be named through the real
  path or through the checkout's own path. No known directory or checkout means outside.

### Forms: `FormSchema`

`prompt(message:schema:url:)` turns an MCP elicitation into a `FormPrompt`, or `nil` when it
cannot be shown in full. The schema comes from an MCP server and is untrusted.

- A form is an object schema (`"type": "object"`) with at most 12 properties. No schema, or no
  `properties`, is a form without fields.
- The schema itself must not have `oneOf`, `anyOf`, `allOf`, `not`, `$ref`, `if`, `then`,
  `else`, `patternProperties`, `dependentSchemas`, `dependentRequired`, `dependencies` or
  `default`, and
  `additionalProperties` must be absent or `false`.
- A property is `string` (text), `number` or `integer` (number), `boolean`, or an `enum` of up
  to 50 distinct strings (choice). Anything else is not a form: a nested object, an array, a
  missing or list-valued `type`, or one of `oneOf`, `anyOf`, `allOf`, `not`, `const`, `$ref`,
  `items`, `properties`, `pattern`, `default`, `dependencies`. A `default` is refused because the server may
  fill it in for a field the user left empty and never saw.
- Limits on a value that the form does not show (`format`, `minimum`, `maximum`, `minLength`,
  `maxLength`) are accepted and left to the server to enforce. What is sent is
  always exactly what the user typed or picked. An `integer` property is a number field: the
  wire's `FormField.Kind` has no integer kind, so a fraction is not refused here.
- Keys and choices must be non-empty, within their length limits, and unchanged by
  `TextSanitizer.plain`, because they are sent back exactly as shown. A `title` becomes the
  label, cleaned; without one the key is the label. A title that would have to be cut (over
  120 characters or 480 bytes after cleaning) makes the schema not a form.
- `required` must be a list of names of these properties.
- Fields come in key order.
- A `url` must be an `http` or `https` address with a host and no user part, at most 2048
  characters, with no spaces or hidden characters. It is shown, never opened by the host.

`validated(_:for:)` checks a filled-in form: no key the form did not show, every required
field present (a required text not empty), every value of its field's kind, text at most
10 000 characters. It returns the values unchanged or `nil`. No values at all (`nil`: the
client sent no form) fit only a form without fields. A form with fields needs the values the
user saw, even when all are optional and none is filled in (`[:]`).

`isShownInFull(_:)` is true only for a form `prompt` could have made: a plain message of at
most 1000 characters, at most 12 fields, plain and distinct keys, plain labels of at most 120
characters, no field of an unknown kind, valid choices, and a page that is a web address.
`carries(_:message:url:)` is true when the form's message and page are those of the request
(an elicitation names both twice) and the message was not cut to fit. `TextSanitizer.plain`
cuts at the character limit and also at four times as many UTF-8 bytes; `carries` compares
with the message cleaned and not cut at all, so either cut shows. A form that fails either
is deny-only and is never accepted.

`plainText(_:)` is the form as lines of text. The `detail` of a form's decision is
`From: <server>` and then those lines (`ApprovalBroker.shown`), so the MCP server's name is
part of what the user reads and of the record an allow must match. A name that cleaning
changes, that is longer than 64 characters or that is empty makes the request deny-only.

### Tests

`Tests/MCHostTests/Drive/ApprovalBrokerTests.swift`, `ApprovalAnswerTests.swift`,
`PendingApprovalsTests.swift` and `FormSchemaTests.swift`. They use a
throwaway project folder and a `RuleEngine` whose home is inside it.

## Live timeline and session reducer

This part is in `Sources/`, but nothing calls it yet. The engine's event pump, a later task,
will. Two pure values in `Sources/MCHost/Drive/` turn a driver's `AgentEvent`s into what the
UI renders.

### `LiveTimeline`

`LiveTimeline` (`LiveTimeline.swift`) is one per session. It turns `item` and `textDelta`
events into the `TimelineItem`s to store. The caller passes the clock in, so a replay of the
same events at the same times rebuilds the same items with the same ids.

- **Coalescing.** The first delta of an item is returned at once. Later deltas grow the item
  and are returned at most every `flushInterval` (50 ms, spec §8a.2): from `apply` when one is
  due, else from `flush(at:)`, which the caller runs on a timer. A delta is appended in place,
  so each delta costs only its own length.
- **Sanitizing.** Streamed text is kept raw and passed whole through `TextSanitizer.multiline`
  before it is returned, so an escape sequence split across two deltas is still removed. The
  text of `userMessage`, `assistantText` and `notice` items is sanitized the same way.
- **Bounds.**
  - A message is cut at `maxTextBytes` (256 KiB) with `…`.
  - Raw text is kept up to `maxRawBytes` (1 MiB) per stream. The delta that crosses it keeps
    the whole scalars that fit.
  - The shown text is sanitized in full and then cut at the cap on a Character boundary
    (`fitBytesReportingCut`), so whether it was cut is known exactly, even before a grapheme
    cluster of many bytes. A stream that is cut, at its raw bound or at the cap, never
    changes again and is not returned again.
  - A text equal to the one last returned is not returned again: a delta of escapes or
    hidden scalars only changes nothing shown. The stream keeps the hash of the last text,
    not a copy.
  - All open streams together hold at most `maxSessionRawBytes` (32 MiB). Past that, the
    oldest other streams are closed as they stand.
- **Replacement.** An `item` with a streamed item's id is the final version. It replaces the
  streamed one, and later deltas for that id are dropped. An item may replace one of another
  kind.
- **Tracking.** At most `maxTracked` (1 024) open streams, running tool calls and finished
  streams are followed. A stream that ends for any reason (final item, close, budget,
  tracking limit) is marked finished. Its unsent text is returned, and a late delta cannot
  overwrite the stored item with a fragment.
- **A turn that died.** `closeOpenItems(reason:at:)` returns, in order:
  - unsent text;
  - every running tool call as `failed`, through `ToolCall.with(status:)`, which keeps every
    other field;
  - one `notice` with `reason` as plain text (at most 200 characters, or "The turn ended
    early." when blank). Notice ids come from a per-session counter in their own namespace
    (`octopod-notice-1`, `-2`, …).

  The engine calls it only when a turn died.

### `SessionReducer`

`SessionReducer` (`SessionReducer.swift`) maps one event to a `SessionDelta`. A delta holds
only what differs from the stored `SessionInfo`, so an empty delta means nothing to save.
`SessionInfo` carries no conversation id, so the caller passes the known one
(`knownConversationId`, required; `nil` when none is bound yet).

| Event | Delta |
|---|---|
| `ready` | `conversationId` when it differs from the known one; `mode` and the model when they differ; `idle` after `errored` or `interrupted` |
| `turnStarted` | `working`, or `waitingOnMe` while a decision is pending |
| `turnEnded` | `idle`, `finishedTurn`; `needsLogin` for a `failed(.auth, …)` turn |
| `approvalCancelled` | `working` when the session waited and no decision is pending any more |
| `metrics` | merged into the session's metrics: context clamped to 0…100, non-finite values and negative costs ignored, the model name plain text of at most 80 characters |
| `background` | the full set, at most `BackgroundTaskInfo.maxTasks`; `.some(nil)` when it became empty |
| `notice(.authRequired)` | `needsLogin` |
| `exited` | `crashed` → `errored`; `endOfStream` mid-turn → `interrupted`; `requested` → no status (the host sets it). `finishedTurn` when a turn ran |

A pending decision does not keep a session waiting past its turn. A turn's end expires pending
decisions (spec §5), so `turnEnded` always idles.

### Feeding the timeline service

`TimelineService` (`Sources/MCHost/Timeline/TimelineService.swift`) takes the items through its
push API.

- `ingest(sessionId:items:reset:)` stores the items. With `reset` it forgets every stored item
  first.
- `seed(sessionId:history:)` replaces the store with the conversation so far. Watchers get it
  with `reset`, and live items ingested later follow it in order.
- `markAuthor(_:sessionId:itemIds:)` marks user messages someone other than the user sent (a
  standing grant's, `HostEngine.markGrantAuthored`). `store` stamps the mark on a
  `userMessage` with that id as it is stored (`TimelineItem.author`) and cleans an author a
  driver set off every item. An item already stored is marked and pushed again. A session
  keeps as many marks as items (`Settings.maxItems`), across a reset;
  `HostEngine.restoreAuthors(of:)` reads them from `TimelineAuthorStore` before any driver of
  the session starts (launch, resume, attach) and before a cold history is read. See
  [supervisor.md](supervisor.md#who-sent-a-message).
- **Watching with a cursor.** `watch(_:after:client:)` answers with the items stored or
  replaced after the cursor item was first stored (`TimelineStore.changes(after:)`), or with
  everything and `reset` when the cursor is nil or not stored. A cursor that a seed (a reset
  ingest) stored also gets everything with `reset` (`TimelineStore.seededThrough`,
  `markSeeded`): a seed stores each item once, so it cannot tell what changed since the
  client took its cursor, and a client cut off before the seed (a host restart, a relaunch,
  a hand-off) may hold that item, or one before it, half streamed. A cursor on an item
  stored live after the seed is answered with what changed after it, as before. The cost: a
  client that reconnects to a session with nothing live since its seed gets the session's
  items again (`TimelineServicePushTests.aCursorFromBeforeASeedGetsEverythingAgain`).
- **Fed sessions.** Either call marks the session fed. Its tailer is dropped, a later watch
  reads no transcript, and `move` refuses it. The transcript tail loop stays for the tmux
  engine until that engine is removed.
- **Pacing.** Apart from the answer to its watch, a watcher gets at most one push per pace
  and session. Each watcher has its own pace (`Watcher.refreshPace`), by its client's
  `TimelineClient.pacing`:
  - `fixed`: `pushInterval` (50 ms). A `TimelineClient` made without a pacing (tests) has it.
  - `adaptive`: a client that announced `ClientFeature.timelineAppend`. `DeltaPacer`
    (`Sources/MCHost/Timeline/DeltaPacer.swift`) gives 50 ms while nothing waits in the
    client's push lane, 50 ms more per two lines waiting (`ClientOutbox.backlog`), at most
    250 ms, and narrows again as soon as the lane drains (spec §8a.7).
  - `slow`: an older client, which gets a growing message whole each time: at most every
    250 ms.

  Then:
  - `ingest` pushes at once only to a watcher whose pace has run out;
  - the others get their items when their pace runs out: `schedulePacedPush` waits (through
    the injected `sleep`) until the earliest held-back watcher's last message is
    a pace old, pushes, and schedules again while another still waits. One such
    push per session at a time (`SessionTimeline.pacedPush`); unwatching the last watcher or
    removing the session cancels it. So a first token waits at most 50 ms, never a whole tick
    (spec §8a.1; `HostLatencyTests.aFirstDeltaHeldByThePaceLeavesWhenThePaceRunsOut`);
  - the tick (`interval`, 100 ms) still pushes what is owed, for a tailed transcript too;
  - a tick within a pace of an `ingest` push skips that watcher. For a fed session the tick
    also waits out a pace longer than its own interval, so a slow client's updates stay
    250 ms apart.
- **Appends.** For a client that reads them (`TimelineClient.appends`), an item it holds whose
  text only grew goes as `timelineAppend` with the new text
  (`Sources/MCHost/Timeline/TimelineService+Appends.swift`, spec §8a.7, R25). So a long answer
  costs its length on the wire, not its length times the number of updates.
  - The store counts, per entry, the updates that were not text added at the end
    (`TimelineStore.Entry.rewrites`, from `TimelineItem.extends`: same kind and time, the old
    text a prefix of the new) and the text's length in Unicode scalars (`scalars`).
  - Each watcher remembers, for the last 32 text items it was sent (`Watcher.maxSentTexts`),
    the `rewrites` and `scalars` the client holds (`noteText`). An item with a matching
    record is sent as appends of at most `appendBytes` (15.5 KiB of UTF-8) each, from the
    held length on; one without (forgotten, rewritten, or never sent) goes whole. An item
    whose text did not change sends nothing.
  - Appends count against the push's byte budget and the client's room like whole messages;
    what does not fit goes in the next push, from where the record says.
  - A reset forgets every record, so after it each item goes whole first.
  - **A final whole copy.** An item that was sent appends goes whole once more when it has
    finished: another item was stored after it (`TimelineStore.newestId`), or it has not
    grown for `Watcher.finishQuiet` (1 s, checked at every push and tick;
    `Watcher.noteFinished`). It goes after what else is pending, so a newer item's first
    token is not held up by it. A client whose text went astray without its offsets showing
    it still ends with the host's text. If the item grows again, appends follow as before.

  `SessionTimeline` and `Watcher` (`Sources/MCHost/Timeline/SessionTimeline.swift`) hold
  each session's store, flag and watchers, and each watcher's pacing.

  A burst never fills a slow client's outbox. Past `maxItems` pending ids, the watcher is reset
  instead.
- **Bounds.** The usual bounds apply: at most `maxItems` (5 000) items and `maxSessionBytes`
  (32 MiB of encoded items, spec §8a.2) per session, the oldest going first except the newest
  plan (`TimelineStore.totalBytes`), and unknown or oversized items are dropped. `maxMessageBytes` is 768 KiB, so a message at
  `maxTextBytes` fits even when each character encodes as two bytes.

### Tests

- `Tests/MCHostTests/Drive/LiveTimelineTests.swift` covers coalescing, sanitizing, every bound,
  the cost of many small deltas, eviction and closing.
- `Tests/MCHostTests/Drive/SessionReducerTests.swift` covers every row of the table.
- `Tests/MCHostTests/TimelineServicePushTests.swift` covers the push API and pacing, with a
  manual clock: a 10 000-item burst against a slow client, and fed versus tailed sessions.

## Engine integration

`HostEngine` drives every session through an `AgentSession`. The code is in `Sources/MCHost/Engine/`:

| File | What it holds |
|---|---|
| `SessionRegistry.swift` | The live drivers by session, each with its pump task, its transport and the conversation it reported |
| `HostEngine+Drive.swift` | `ensureRunning`, `launchSpec`, conversation checks, `stopAgent`, `DriveState` |
| `HostEngine+DriveEvents.swift` | `handle(_:from:)`: what each `AgentEvent` changes |
| `HostEngine+Shutdown.swift` | `agentExited`, `lostContact`, `shutdownSessions` |
| `TerminalHandoff.swift`, `HostEngine+Handoff.swift`, `HostEngine+HandoffSignIn.swift`, `HandoffState.swift` | The terminal hand-off ([below](#terminal-hand-off)) |
| `LingeringTerminals.swift`, `HostEngine+Lingering.swift`, `Sources/MCHost/Sessions/TmuxPane.swift` | Agents that run without the engine: old terminal sessions and agents it cannot take over ([below](#lingering-sessions)) |
| `OrphanReaper.swift` | Killing the agents a dead host left behind ([resilience.md](resilience.md#orphaned-agents)) |
| `Sources/MCHost/Drive/AgentRuntime+Live.swift` | `AgentRuntime.live` and `AgentRuntime.unavailable` |

### The runtime

`AgentRuntime.live(log:)` makes a `SubprocessTransport` per agent and a `ClaudeSession` or `CodexSession` over it. Its clock is the wall clock: drivers measure request deadlines on it, so it must move. A Claude launch spec with an unsafe value makes no session.

`AgentRuntime.unavailable` has no driver. It is what an engine gets when none is passed.

### Starting an agent: `ensureRunning`

`ensureRunning(_:)` returns the session's live driver. A session without one gets one (spec R6):

1. A launch that is already under way for the session is awaited (`DriveState.starting`). There is one spawn, however many callers.
2. `admit` refuses the launch: while the host quits; for a session that is being ended (`DriveState.ending`); for one whose `drive` is `terminal`, or whose stored drive, read at that moment, is `terminal`, or that has a hand-off under way (`refuseWhileInTerminal`; tmux is never asked); for one whose broker was lost; and for one in a crash loop.
3. **One writer.** If an earlier agent of the session was stopped and its pump has not handled its last event yet (`DriveState.draining`), the launch waits for that pump.
4. `launchConversation` picks the conversation. A stored `conversation_id` is resumed (`.resume`); without one a new conversation gets the session's id (`.new`). A stored id must be a UUID, must be the oldest session's with that id, and no live session may hold it. After `launchSpec`, a launch (not an attach) that resumes a conversation a terminal session from before the update may run is refused (`lingeringHold`, [below](#lingering-sessions)).
5. `launchSpec` builds the `AgentLaunchSpec`: the agent's executable from `HostConfig` (for Codex also the one the agent inventory found), the folder from the session's `LaunchRecord` (its worktree when it has one), its mode, model and effort, the app's environment through `AgentEnvironment.scrubbed` with the login shell's `PATH`, and `gitRoot`.
6. The runtime makes the driver, and `start()` runs its handshake.
7. `greeting` reads the driver's events up to its `ready`, which both drivers emit before `start()` returns. The conversation it reports must be a UUID that no other session holds, stored or live. This runs before the pump exists, so a refused agent never changes the session. A driver that ends without `ready` is refused.
8. `recordProcess` stores the process identity. A process that cannot be recorded (its program cannot be read, or the store fails) fails the launch: after a host crash nothing could find it again. A failed launch forgets the record, except when it was refused because another agent already runs for the session: then that agent's process is recorded again.
9. For a resumed conversation that is not in the timeline yet, `history()` seeds it (`TimelineService.seed`).
10. `admit` runs again, and the session must still exist.
11. `register` creates the pump and registers the driver with its launch number and its conversation, in one step. The pump handles the greeting first. A registry that refuses fails the launch, and the pump handles nothing.

Any failure after step 6 stops the driver before `ensureRunning` throws. That driver has no pump, so `stopUnregistered` (`HostEngine+Handoff.swift`) reads its exit: the stop counts only when the driver's own `exited` was read (by `greeting`, or from its events within 5 s after the stop) and, for a `DurableSession`, `brokerFailure()` is nil. Otherwise the session joins `DriveState.unreachable` and nothing is started for it, here or in a terminal. The process record is then left as it is: the launch's own process when the launch got as far as recording it, and nothing of this launch when the handshake or `recordProcess` itself failed (the reaper then has no record of that agent).

`launchSpec` always passes `folderTrusted: true`. That only lets the Codex driver ask Codex: it loads a folder writable only when Codex's own user config records the folder as trusted. Octopod's project list is never a statement of trust.

`AgentLaunchSpec.gitRoot` is the session's project when it has a `.git` entry (also for a session that runs in a worktree of it), else `nil`. No driver reads it yet.

### Conversations

- A conversation is bound to its live session when the driver is registered. `conversationIsFree` is the one check: no other stored session, no other live session and no terminal session from before the update that names it (`lingeringHolder`; launches also check the TUI's folder, `lingeringHold`) holds it, compared without case. A store that cannot answer says "held".
- A live agent that later reports another conversation (`ready` again) goes through `bindConversation`. A refused one is stopped (`dropAgent`); the session becomes `errored`, with a notice.
- The conversation is stored once the agent has taken a message for it: when the first prompt's `send` is accepted, and at `turnStarted` (`keepConversation`). Before that the agent may have nothing on disk, so a later launch starts a new conversation instead of resuming one that does not exist.
- The Resume list (`resumeConversation`, `Sources/MCHost/Lifecycle/HostEngine+Relaunch.swift`) stores a new session bound to the chosen conversation and calls `ensureRunning`, which resumes it. No tmux session and no settings file are made. A failure rolls the session back.

### The session's mode

`SessionInfo.permissionMode` is the user's choice and is not overwritten by `ready`. The mode the live agent reports is kept in `DriveState.agentModes` (an agent may run a narrower one: Codex in a folder it does not trust).

### A cold session's conversation

A session without an agent shows what its agent left on disk. `seedColdHistory` reads it once per run, off the engine's actor, and seeds the timeline:

- when a client first watches the session (`watchTimeline`);
- at start, for a session that was mid-turn, before its restart notice is added.

`ColdHistory` (`Sources/MCHost/Engine/ColdHistory.swift`) reads a Claude transcript through `ClaudeHistory`, and a Codex rollout through the rollout parser. The rollout is found under `<home>/.codex/sessions/<yyyy>/<mm>/<dd>` by the thread id in its file name; the id must be a UUID, at most 512 day folders are looked into, and the path must pass `CodexRolloutPath.validate`. The home is the one the engine was given (`HostEngine.agentHome`); an engine without one reads nothing.

When the session's agent starts later, the driver's own `history()` is not read again: what is shown stays, and live items follow it.

### The pump: `handle(_:from:)`

Each registered driver has one task that reads its `events` and calls `handle` for each, in order. An event of a session that is gone is dropped.

| Event | What the engine does |
|---|---|
| `item`, `textDelta` | Applies it to the session's `LiveTimeline` and stores what comes back (`TimelineService.ingest`). A delta that is held back schedules a flush 50 ms later; the flush waits through `DriveState.flushWait` (a real sleep in the app, a clock the test moves in `HostLatencyTests`) |
| `ready` | Keeps the agent's mode apart, clears the session's restriction, stores the CLI version, clears a sign-in flag. The reducer then sets the model, and makes an `errored` or `interrupted` session `idle` |
| `turnStarted` | Stores the conversation. Status `working`, or `waitingOnMe` while a decision is pending |
| `turnEnded` | Status `idle`. Pending decisions of the session expire. See below for the outcome |
| `approval` | `approvalArrived` (`HostEngine+Approvals.swift`): a rule answers it at once, with a record, or it becomes a pending decision held in `PendingApprovals`. See [rules-and-decisions.md](rules-and-decisions.md#the-decision-flow) |
| `approvalCancelled` | The held decision is removed from `PendingApprovals` and expired, before the reducer runs, so the session goes back to `working` |
| `metrics`, `background` | Stored in the session (`model`, `contextUsedPercent`, `costUSD`) or kept in memory (`backgroundTasks`), and announced |
| `limits` | Kept per agent in `HostEngine.limits` |
| `notice(.authRequired)` | Flags every session of that agent as needing a sign-in, until a handshake or a turn of the flagged session succeeds |
| `notice(.warning("codex-folder-untrusted"))` | Sets `SessionInfo.restriction` to `untrustedFolder`, until the session's next `ready` |
| Other notices | Nothing. No notice becomes conversation text, and no notice's text is logged |
| `catalog`, `inputState`, `mcp` | Nothing yet |
| `exited` | See [When an agent's process ends](#when-an-agents-process-ends) |

The reducer is given the session with its in-memory background work, so an unchanged set announces nothing.

How a turn ends:

- `completed`: text still waiting is stored. The phone gets `finished`, unless the session has background work (the agent then goes on by itself).
- `interrupted`: running items are closed, with the notice "The turn was interrupted."
- `failed`: running items are closed, with a notice in fixed words for the failure kind. The phone gets `loginRequired`, `limitReached` or `errored`. The agent's own failure text is not shown.

### When an agent's process ends

`exited` is a driver's last event. `agentExited` removes the driver from the registry, expires the session's pending decisions and forgets the recorded process.

Each registered driver has a launch number (`SessionRegistry.generation(of:)`), and its pump passes it with every event. An exit removes the driver and forgets the process only when the registered driver is its own, or none is registered. A driver from a later launch is never removed by an earlier one's exit.

| `AgentExit.reason` | Session | Conversation |
|---|---|---|
| `crashed` | `errored`; the phone gets `errored` | Running items closed; notice "The agent stopped unexpectedly." followed by the last line of its stderr, cleaned and cut to 120 characters. The third crash within a minute gets the crash-loop notice instead |
| `endOfStream`, mid-turn | `interrupted` | Running items closed; notice |
| `endOfStream`, while `idle` | `interrupted`, never `idle`: the session reads as needing a resume | Notice |
| `requested` | Unchanged. Whoever stopped the agent sets the status | Text still waiting is stored |

**Crash loops (spec §6.6).** `noteCrash` counts crashes per session. Three within 60 s (`HostEngine.crashLimit`, `crashWindow`) make `ensureRunning` refuse the session, so nothing starts its agent by itself. `resumeInterrupted`, the user's own Resume, clears the count and tries again.

**A lost broker is not a crash.** When the driver's transport is a `DurableTransport` whose `failure()` is set, `lostContact` handles the exit instead: the stream's end then says nothing about the agent, which may still run. The check runs before the session's row is read, so nothing read before its suspension is stored after it. The session becomes `interrupted` with a notice, and it is kept in `DriveState.unreachable`, so `ensureRunning` starts nothing for it until a look at that session's broker (`recheckBroker`, `HostEngine+Durability.swift`) says otherwise: a broker that runs is attached, a dead one's agent is reaped by identity and its journal collected. Events that end without `exited` are the same loss (`eventsEnded`). The app's runtime hands out `BrokerTransport`s (`AgentRuntime.brokered(by:)`).

What `stop()` returns is never used. Only `exited` says how a process ended.

### Stopping

- `stopAgent(of:)` waits for a launch under way, removes the driver from the registry, parks its pump in `DriveState.draining`, stops it and waits until the pump has handled the last event. It returns whether the stop is proven: a durable transport reports no `failure()` afterwards. A session with no driver whose broker an earlier run left is attached and stopped (`stopColdAgent`). `retire` and a rolled-back start use it; when the stop is not proven, the session, its row and its checkout stay, unreachable, and `retire` answers `agent not stopped`.
- `retire` marks the session as ending first, so no launch can begin for it while it is being stopped and removed.
- `shutdownSessions(within:)` lets go of every agent when the host quits: an agent under a broker is detached and runs on. See [resilience.md](resilience.md#what-the-engine-does-when-the-host-stops).

### Terminal hand-off

A session is driven by its structured agent or by a terminal, never both (spec §6.9). `SessionInfo.drive` says which, and it is stored. The terminal is a window of the app's tmux server, named like the session (`SessionInfo.name`), running the agent's own TUI on the session's conversation. The host types nothing into it and reads nothing from it.

`TerminalHandoff` (`Sources/MCHost/Engine/TerminalHandoff.swift`) is the tmux side. It keeps no state and asks tmux each time.

| Call | What it does |
|---|---|
| `command(for:conversationId:)` | `ClaudeLaunch.terminalResume` (`claude --resume <id> --permission-mode <mode>`) or `CodexLaunch.terminalResume` (`codex resume -- <threadId>`). The id must be a UUID and the executable an absolute path without control characters. Otherwise `noConversation` or `agentMissing` |
| `hasWindow(_:)`, `isOpen(_:)` | Whether `tmux list-sessions` names the session. When tmux cannot answer, `hasWindow` throws `tmux("list")` and `isOpen` is true |
| `open(_:conversationId:cwd:env:isDriven:)` | Refused with `stillDriven` when the caller says the session has a live agent, and with `alreadyOpen` when tmux has the window. Then `TmuxController.start`. A window that fails to start is killed |
| `processes(of:)` | The window's pane processes as `ProcessIdentity` (pid, group, start time), read through the engine's `OrphanReaper.Probe`. At most 8 |
| `close(_:processes:)` | `kill-session`, then `list-sessions` until the window is gone, then the probe until the processes are gone. Each wait is 40 polls, 50 ms apart. A process that outlives its window gets `SIGKILL` to its group, only if it is the same process (pid and start time) and leads that group; it is then asked for 10 more polls. A close takes 4.5 s at most. A process whose recorded start time cannot be compared never counts as gone. A window that stays throws `tmux("still open")`; a process that stays throws `tmux("still running")` |

`HandoffFailure.tmux` carries one of these fixed words, never tmux's output.

`TmuxController.start` refuses a start folder that is not absolute or holds `#` or a control character (`TmuxError.invalidDirectory`): tmux expands formats in the folder of `-c`, and `#(…)` would run a command.

`HostEngine+Handoff.swift` is the engine side. `HandoffState` (`HandoffState.swift`, `HostEngine.handoffs`) holds the flights under way (`flights`: `open`, `comeBack`, or the tick's `tidy`), the processes of each open window (`processes`) and the sign-in opens under way (`signIns`). The processes are kept in the store too (`Store.saveTerminalProcesses`, table `terminal_processes`, at most 8 per session): after a host restart `terminalProcesses(of:)` reads them from there. A store that does not take them is logged and the memory keeps them. A store that cannot be read when they are needed counts as "the agent there runs": a laptop's return asks for a proof, and a return is refused (`HandoffRefusal.store`) until the store answers.

**Open** (`ClientMessage.openInTerminal`):

1. The session id is bounded (1 to 128 bytes). From a laptop the request needs a presence proof for `PresenceStatement.openInTerminal(sessionId:interrupt:)`, checked by `PresenceGate` ([presence-and-phone.md](presence-and-phone.md)).
2. `handOff` first waits for a launch of the session that is under way (`DriveState.starting`), so no flight begins beside one. Then it reads the session and gives it a flight, with no suspension in between. A session that is being ended (`DriveState.ending`) is refused. A repeat while the same flight is under way, or for a session already in a terminal, answers nothing and changes nothing. Any other request during a flight, and every request during the tick's `tidy`, is refused as busy. A session without a `drive` is refused.
3. Checks that need no stop come first: a `working` or `waitingOnMe` session needs `interrupt: true`; the session must have a stored conversation that only it holds; `launchSpec` must give a folder; the agent's executable must exist; tmux must have no window. These checks wait, so the turn and the conversation are read from the store again right before the stop.
4. `stopForTerminal` stops the agent with `stop()`, never `detach()`, and waits for its pump to end. Before the stop it notes the driver's launch number (`SessionRegistry.generation`) in `HandoffState.exitWatch`. `agentExited` calls `noteExitHandled`, which marks the watch only for that launch. The stop counts as seen only with that mark, when `DriveState.unreachable` does not name the session and, for a `DurableSession`, `brokerFailure()` is nil. What `stop()` returns is not used. A driver that is draining (`DriveState.draining`) is awaited first. When the registry has no driver for the session, the session has no agent unless `DriveState.unreachable` names it: a driver leaves the registry only through `agentExited`; through `stopAgent` or `dropAgent` (whose pump is then awaited as draining); through `lostContact`, which marks the session unreachable; or it was never registered, and a launch that failed after `start()` marks the session unreachable unless its driver's exit was read (`stopUnregistered`).
5. An agent not seen to exit opens no window. The session becomes `interrupted` and unreachable, as in `lostContact`.
6. The session becomes `idle`. A turn that was interrupted closes with the notice "The turn was interrupted to open the conversation in a terminal."
7. `drive: terminal` is stored, not yet announced. From here `refuseWhileInTerminal` refuses every launch, also after a host that dies now.
8. `TerminalHandoff.open` runs with the registry's answer as `isDriven`, in the launch record's folder. Its environment is `terminalEnvironment`: `PATH` and, for Claude, `CLAUDE_CONFIG_DIR`, both from the scrubbed launch environment. `TmuxController` removes API-key variables from the window's command as for every window.
9. The session is stored `idle` and announced with `drive: terminal`. If the window did not start, the session ended meanwhile, or the store fails, `abandonOpen` closes the window and stores `drive: structured` again, but only when the close saw the window and its processes gone. Otherwise, and when that write fails, the session stays `terminal`, nothing starts beside it, and the reconcile tick returns it once the window is gone.

Only the hand-off needs tmux. When tmux cannot run, open and return are refused ("the terminal did not answer") and the agent is left as it was; sessions start and run without it.

**Return** (`ClientMessage.returnFromTerminal`): from a laptop, while the terminal's agent runs (`terminalAgentRuns`), the request needs a presence proof for `PresenceStatement.returnFromTerminal(sessionId:)`, because the return ends that agent. The agent runs when the processes read at the open still run (pid and start time); without those, when tmux has the window; and whenever tmux cannot say. A request without a proof is answered with `ServerMessage.failure` and the code `presenceRequired`, and changes nothing; a proof that does not verify is answered with the gate's own text. When the agent has exited no proof is asked. Then `TerminalHandoff.close` with the processes remembered at the open, from the store after a host restart (read from the window only when none was kept). Only then is the session stored and announced with `drive: structured` and `idle`. The session leaves `DriveState.driven`, `seeded` and `looked`, so the timeline is seeded again with what was said in the terminal: from the agent's files when the conversation is next watched (`seedColdHistory`), and from the agent's history at its next launch (`seedHistory`). No agent is started by the return: it starts on the next input.

**The reconcile tick** (`reconcileTerminals`, called by `reconcileSessions` every 5 s):

- A session in a terminal whose window tmux no longer lists returns, through the same code as Return. tmux is asked again first.
- A session with `drive: structured` whose name tmux lists gets that window closed (`settleStray`), under a `tidy` flight. No hand-off leaves such a window, because an open stores `terminal` before it starts one.
- `reconcileSessions` calls `reconcileTerminals` even when reconciling the old engine's sessions failed.

**Refusals** are `ServerMessage.error` with fixed text (`HandoffRefusal`): "the session is working", "the session has no conversation yet; send a message first", "the agent is not installed", "a terminal is already open for this session", "the agent was not seen to stop", "the agent is still running", "the terminal did not answer", "the terminal's agent is still running", "another hand-off of this session is under way", "this session is not driven by Octopod", "the session ended", "the session's launch record could not be read", and the shared "unknown session" and "store failure". Each has a code in `HostErrorCode.fixedTexts` (`HostErrors.swift`). The connection adds the request and session as the error's subject (`ServerMessage.answering`).

`retire` of a session in a terminal kills its window (`HostEngine+Sessions.swift`). While a flight of the session is under way, `retire` is refused as busy: the hand-off owns the agent and the window until it is over.

**Sign-in in a terminal** (spec §6.7, §9.3). `HostEngine.openSignInTerminal(_:)` starts Claude's own sign-in, `claude auth login`, in the window `login-claude` and returns that name. `signInTerminalIsOpen(_:)` says whether the window is there (nil when tmux cannot say), and `closeSignInTerminal(_:)` closes it as a session's window is closed.

- The window is on the sessions' tmux server, not on `LoginCoordinator`'s private one (`mission-control-login`). A client's terminal attaches only to the sessions' server: on the Studio directly, from a laptop through `mc-relay`, whose attach accepts a name of `[a-z0-9-]{1,64}`.
- A call while the window is open returns the name and restarts nothing. The engine runs one open per agent at a time (`HandoffState.signIns`): a second caller gets the first one's result. If the start fails and the window is there after all, the name is returned. Nothing is killed on a failed start.
- Only Claude: any other agent is refused ("the agent is not installed"), as is a Claude without an absolute executable path. Codex signs in through its protocol.
- The window gets `BROWSER=/usr/bin/true`, the login shell's `PATH` and `CLAUDE_CONFIG_DIR` when the app has one, and runs in the host's data folder. The host types nothing into it and reads nothing from it.
- The reconcile tick ignores it: it is no session's window.
- No client message calls these yet. They are the host calls for the sign-in sheet's button. Whoever serves a message with them checks presence first: a local client, or a remote one with a proof.

**Nothing types into a window.** No handler types into a tmux pane or reads its screen any more (task D1, [session-engine-tmux.md](session-engine-tmux.md)). A message, a command, a mode, a model change or a restart for a session with `drive: terminal` is refused with "this conversation is open in a terminal" (`HostEngine.driveRefusal(for:)`), and so is an interrupt (`terminalInterruptRefusal`, `HostEngine+HandoffSignIn.swift`). The terminal engine's `sendNow`, `answerTrustPrompt` and `submitLoginCode` get "not available" for any session. The sign-in link scan reads recent output, not a pane. So nothing is typed into, or read from, a hand-off window.

Not done here: a Codex fork that is still loaded read-only in the process that made it is not unloaded before the fork's own session opens in a terminal. `CodexMethod` has no unload request.

### Lingering sessions

Two kinds of agent can run on the Studio without the engine driving them. `HostEngine+Lingering.swift` lists them and holds what they may run; `HostEngine+LingeringEnd.swift` lists the second kind and ends either only when the user clicks End. The state is `LingeringState` (`HostEngine.lingering`).

**Terminal sessions from before the update.** A build from before structured sessions ran each session's TUI in a window of the app's tmux server. Migration 18 reset the sessions table, so the store no longer knows those windows, and their TUIs may still run.

- `listLingeringTerminals` runs at `start(after:)`, right after `reattachSessions`. It asks tmux for every pane (`TmuxController.panes`: `list-panes -a -F` with `TmuxPane.format`, which carries `#{session_id}`) and reads them with `TmuxPane.parse`: at most 256 panes. A line longer than `TmuxPane.maxLineBytes` (16 KiB) is read up to that many bytes: the five fields before the command come first, and the command's start, which names the agent and its `--resume` or `--session-id`, is kept, so a TUI of the old engine whose start prompt made its line longer is still listed with its conversation. A session name `TmuxController.validate` refuses, a session id that is not `$` and 1 to 12 digits, a pid that is not above 1, or another shape is skipped.
- `LingeringTerminals.find` keeps, per tmux session, the first live pane that runs `claude` or `codex` (`reading`) and whose pid the kernel gives a start time. A pane runs an agent when its start command's program has that file name (after `/usr/bin/env`, its `-u NAME` and `NAME=value`); failing that, when any word of the command does (a path with a space, odd arguments); failing that, when the kernel names that program for the pane's process (`OrphanReaper.Probe.executable`). Only the first way reads a conversation and a folder.
- Left out: dead panes, names longer than 64 bytes, the windows of sessions stored with `drive: terminal` (I4's hand-offs) and the sign-in windows `login-claude` and `login-codex`. A window that shares a driven session's name is listed, and the hand-off tick (`reconcileTerminals`) does not close it.
- The conversation is read from the command line: Claude's first `--resume`, `-r` or `--session-id` (also with `=`) whose value is a UUID, before `--`; Codex's `resume <id>` or `resume -- <id>` as its first words. The folder is Codex's `--cd`, `-C` or `--cd=` (absolute), else the pane's folder (absolute), standardized with symlinks resolved; else unknown.
- **What a TUI holds** (`LingeringTerminal.holds`). A TUI may switch conversations (`/clear`, `/resume`), and an old Codex TUI on a new thread names none. So a TUI holds the conversation it names, and every conversation of its agent in its folder; with no readable folder, every conversation of its agent. A conversation this run started new (`LingeringState.fresh`, noted when a launch, not an attach, on a new conversation registers) is held only by a TUI that names it. **Known limit:** an old TUI that `/resume`s such a conversation is not seen until a restart of the host, after which the folder rule holds it again. `conversationIsFree` counts the named id.
- **Launches.** `spawn` checks a launch (not an attach) that resumes a stored conversation with `lingeringHold`, after `launchSpec`, with the launch's folder: it refuses with `AgentFailure.refused("conversation in old terminal <name>")`, whose `message` is "This conversation is still open in the terminal session <name> from before the update. End it first." (code `busy`). The Resume list (`resumeConversation`) checks the same with the project's folder and answers the same text. The name passed `TmuxController.validate`.
- **Until the first good listing** (`LingeringState.checked`, cleared at the start of `start(after:)`), the same places refuse with `refused("checking old terminals")`: "Octopod is still checking for terminal sessions from before the update. Try again in a moment." (code `busy`). Automatic resume goes through `spawn` and is refused the same way, and a session whose live agent runs a conversation this run did not start new (one re-attached at start) takes no message, fork or terminal (`conflictRefusal`). The host serves no client before its engine's start. A listing that fails while no tmux server can run counts as a good, empty one. `TmuxController.serverIsAbsent()` decides from the socket alone, at each of `socketPaths` (`$TMUX_TMPDIR` of the app's environment when it names a folder, and `/tmp`, each `tmux-<uid>/<server>`): a `connect()` (`TmuxSocketProbe`, `Sources/MCHost/Sessions/TmuxSocket.swift`) that fails with `ENOENT` (no file) or `ECONNREFUSED` (a stale file) is no server; one that connects is a live server, and any other error says nothing. Only when every path is "no server" is the server absent. tmux's program is not looked at. The probe is `.system` in `HostRuntime` and `.assumeLive` (nothing looked at, so a failure stays a failure) everywhere else.

**A check that keeps failing** (`HostEngine+LingeringCheck.swift`). After `lingeringStuckAfter` (3) failed listings in a row with none good, `ServerMessage.lingeringCheckFailed(true)` goes to every client (and to a new one after its snapshot), and each session that waits for the check (`conflictRefusal`) gets a notice that points to the banner. Two ways out, both the user's:
- `ClientMessage.retryLingeringCheck` lists now and answers `lingeringCheckFailed(<still stuck>)` and the list. A retry while the check is not stuck, or within 1 s of the last listing (`lingeringRetryPause`), lists nothing and answers the state alone.
- `ClientMessage.skipLingeringCheck(proof:)` sets `checked` without a listing, is logged, and answers `lingeringCheckFailed(false)`. From a laptop it needs a presence proof for `PresenceStatement.skipLingeringCheck`. The tick goes on listing; what a later listing finds is held as ever.
A good listing clears the state (`lingeringCheckFailed(false)`).
- **Held sessions** (`markConflicts`, after every listing and after every attach). A stored session whose conversation (stored, or its live agent's) a listed TUI holds is marked in `LingeringState.conflicts`, with a notice in its conversation ("The terminal session <name> from before the update may run this conversation too. Octopod holds this session until you end that terminal in the banner at the top of the window."). While marked, `sendText`, a `fork` command and `openInTerminal` are refused with the same text as a launch. Neither agent is ended. The mark goes when the TUI leaves the list, and with the session.
- A listing that fails keeps the last list and sets `LingeringState.unlisted`. The reconcile tick (`refreshLingering`) lists again while anything is listed or the last listing failed, so a TUI that ended by itself leaves the list. With nothing listed the tick asks tmux nothing more.

**Agents that cannot be taken over** (from the I6 review). A Codex broker whose thread was loaded writable in a folder that Codex no longer trusts refuses every attach: the driver's `threadLoaded` fails with `handshakeFailed(CodexSession.unexpectedSandbox)` (or `refused(CodexSession.untrustedFolder)` for bypass), and the driver lets go of the process (`refuseStart`, detach). `spawn` calls `noteRefusedAttach` when a driver's `start()` fails on an attach: a Codex session with one of those two codes (`untakeableCodes`) is listed. A later attach that goes through, and `forgetDrive`, take it off the list. A session the store cannot read stays listed, as "session".

**The list.** `lingeringList()` is the terminals, then the listed sessions that are still stored, as `LingeringSession` (at most 64). `publishLingering` sends `ServerMessage.lingeringSessions` to every client when the list changes; `subscribe` sends it to a new client after its snapshot when it is not empty.

**End** (`ClientMessage.endLingeringSessions(ids:proof:)`, on the slow lane). From a laptop it needs a presence proof for exactly these ids, in this order (`PresenceStatement.endLingering`, see [presence-and-phone.md](presence-and-phone.md)). 1 to 64 ids, each at most 160 bytes, each handled once, one at a time; an id already being ended is skipped.

- `terminal:<name>`: tmux is asked for its panes again. Only while a live pane with the listed tmux session id has the listed pid, still reads as the listed agent (`reading`: the command, or the kernel's program), and the kernel gives that pid the listed start time, `TerminalHandoff.close(sessionId:process:)` runs: `kill-session -t $<n>` (tmux never gives that id to another session while the server runs), a wait until `list-sessions -F #{session_id}` no longer shows it, then until the process is gone; a process that outlives its window gets `SIGKILL` to its group only if it is still that process and leads its group. Nothing else is signalled.
- `agent:<session id>`: the session must still be listed and stored and have no driver (one that has a driver is taken off the list; one being launched answers "session is busy"). `stopColdAgent` attaches to its broker for a moment and stops the agent; it counts only with `exited` and no broker failure. The session stays; its next start launches its own agent.
- The reply is `lingeringSessions` with the list after a fresh listing, then the first refusal, if any: "unknown terminal session", "the terminal session changed, so nothing was ended", "the terminal session did not end", "the agent could not be stopped", "tmux failed", "session is busy" or "invalid message". Each has a code in `HostErrorCode.fixedTexts`.

**Names.** Session names are `<project slug>-<first 6 characters of the id>`, and a Claude session resumed from the Resume list takes its conversation's id, as the old engine's sessions did. So a new session can share an old TUI's name. The engine therefore never takes a window's name as proof that it is a hand-off: only sessions stored with `drive: terminal` are left out of the list, and the hand-off tick does not close a listed TUI.

### Tests

- `Tests/MCHostTests/Engine/LingeringTerminalsTests.swift`: the pane listing, command lines, folders and what a TUI holds, with hostile input. `LingeringEngineTests.swift`: listing at start, the launch refusals by id and by folder, the check before the first listing, held sessions, End and End all with identity checks and kills by tmux id, presence, the tick, over `HandoffTmux` and `FakeProcesses`. `LingeringAgentTests.swift`: the Codex agent that cannot be taken over, over `DurableRig`'s fake brokers.
- `Tests/MCHostTests/Engine/TerminalHandoffTests.swift`: the commands, the window, closing and the processes, over a fake tmux (`HandoffTmux`) and a process table (`FakeProcesses`).
- `Tests/MCHostTests/Engine/HandoffEngineTests.swift` (open, proof of exit), `HandoffReturnTests.swift` (return, the tick, the launch guard), `HandoffSignInTests.swift` and `HandoffPaneTests.swift` (the old engine's handlers), with `HandoffAgent` drivers from `Tests/MCHostTests/Support/HandoffHarness.swift`. No tmux, agent or terminal app runs.
- `Tests/MCHostTests/Engine/DriveStartTests.swift`, `DriveEventTests.swift`, `DriveExitTests.swift`: starting, the pump, exits, ending and quitting.
- `Tests/MCHostTests/Engine/ColdHistoryTests.swift`: a cold session's conversation, after a restart too.
- `Tests/MCHostTests/Engine/DriveRecoveryTests.swift`: the start after a restart, resume, the reaper's wiring.
- `Tests/MCHostTests/Engine/SessionRegistryTests.swift`, `OrphanReaperTests.swift`.
- `EngineHarness` builds the engine over `ScriptedRuntime`. `DriveScripts` (`Tests/MCHostTests/Support/Drive/DriveScripts.swift`) has the scripts, the real drivers with short deadlines, and `StubAgent`: a driver whose every move a test decides.
- What tests read or plant in the engine is in the test target (`Tests/MCHostTests/Support/Drive/EngineSeams.swift`), not in `Sources/`.

## Engine: composer, commands, catalog and usage

The client messages of a structured session reach its driver through these files in `Sources/MCHost/Engine/`:

| File | What it holds |
|---|---|
| `ComposeState.swift` | `ComposeState`: tracked messages (`inputs`), catalogs, MCP servers, searches per client, added folders, forks |
| `RecentInputs.swift` | `RecentInputs`: the messages tracked by `clientId`, the connection each answers, and what a repeat gets |
| `HostEngine+Compose.swift` | `sendText`, `cancelInput`, `interruptSession`, mention checks, `inputStateArrived` |
| `HostEngine+Commands.swift` | `runCommand`, `searchFiles`, the host's own commands (export, add a folder, a Codex fork) |
| `HostEngine+Modes.swift` | `setSessionMode`, `modeStatement` |
| `HostEngine+Catalog.swift` | `catalogArrived`, `mcpArrived`, `HostEngine.checked`, `catalogGreeting` |
| `HostEngine+Usage.swift` | `limitsArrived`, `subscriptionUsage`, `codexLimits()` |
| `SessionExport.swift` | The conversation as Markdown, written in the project's own checkout |
| `SessionExport+Rescue.swift` | Moves exports left in a worktree to the project before the worktree is removed |

`HostEngine+Messages.swift` dispatches them. The terminal engine's `sendNow` is answered "not available".

### Messages: `sendText`

1. The text is normalised (`normalizeLineBreaks`), capped at `HostEngine.maxTextBytes` ("text too long") and refused with control characters ("invalid characters").
2. Mentions (`checkedMentions`): only known kinds (`[Mention].known`), at most 64, names up to 256 bytes without control characters, paths up to 4 096 bytes. A path is relative (`ClaudeReplies.isRelativePath`: no `..`, `.`, empty part or hidden character), except an image of the session's upload folder, named by its absolute path (`isUpload`: a file directly in `<root>/attachments/<sessionId>/`). Anything else is "invalid mention".
3. A blank message without mentions is "empty message".
4. A `clientId` the engine already tracks is a repeat (a client resending after its link dropped, spec §7a row 3). It is never sent again, whatever became of the session since (`RecentInputs.repeatAnswer`):
   - a known state is answered with that `inputState`;
   - a send still under way answers nothing now: when that send returns, its answer also goes to the repeating connection (`forwardToRepeaters`); a repeat without a connection waits for that answer (`ComposeState.repeatWaiters`), or until its caller's task is cancelled: it is then let go at once with no answer (`awaitFirstAnswer`, `releaseRepeatWaiter`), so a caller that gives up never waits on a send that cannot return. Every connection (`ControlServer.serve`) passes its outbox, so only in-process callers take this path;
   - a send that may have landed (step "A failed send") answers `mayNotHaveBeenSent` again;
   - the same id for another session is `inputState(.dropped)` for that session and "invalid message".
   A repeat from a connection binds that connection to the message (`RecentInputs.bind`): closed outboxes (`ClientOutbox.isClosed`) are let go, open ones stay bound, at most 4. The agent's later word goes to each.
5. Then the session: a store failure, an unknown session, a session open in a terminal ("this conversation is open in a terminal"), or a session a terminal from before the update may hold (`conflictRefusal`) refuses it, and nothing is sent.
6. `ensureRunning` gives the session's agent; a session without one is started on its own conversation (`.resume`). Then `AgentSession.send`.
7. The answer is `inputState(.delivered)` (the turn started or the message went into the running one) or `.queued`, or the state an `AgentEvent.inputState` already reported. A turn that started sets the session `working` and keeps its conversation (`keepConversation`).

A failed send:

- A failure of `AgentSession.send` that may still have landed (any `timedOut`, or what the driver's `mayHaveReached(after:)` says, such as a `notRunning` under a broker) answers the error `HostEngine.mayNotHaveBeenSent` and no state, so nothing invites a blind resend (`sendFailed`). Its row in `sent_inputs` stays without a state. A repeat of the id says the same, unless the agent has reported the message since; a repeat while the first send is still under way gets that send's answer (step 4). The error carries the code `outcomeUnknown` (`HostErrors.swift`).
- A failure of `ensureRunning` never reached an agent: it is `dropped`.
- Any other failure answers `inputState(.dropped)` and an error. A driver's refusal "Use the command palette for /x" (a typed palette-only command) is passed on as that hint (`paletteHint`); every other failure says `AgentFailure.message`.

Every refusal of a message with a `clientId` before it reached an agent (steps 1–3 and 5) is answered `inputState(.dropped)` first, then the error, so the client's chip never waits for a word that will not come. The session id is echoed back only when it is 1–128 bytes; otherwise the error goes alone. A refused message is not tracked: the same id may be sent again. A message without a `clientId` (an older client) gets no `inputState`.

`RecentInputs` holds each connection weakly, so a connection that went is released. It keeps at most 4 096 tracked messages and forgets the oldest half at a time. A message that was `dropped` stays dropped, and a `delivered` one never goes back to `queued`.

**Across a restart of the host** (Z3 M-2). `RecentInputs` is memory only, so each message with a `clientId` is also kept in the store's `sent_inputs` (`Store+Inputs.swift`, at most 4 096, the newest):

- before it goes to the agent, with no state (`keepSent` in `deliver`): a host that dies before it hears back cannot tell whether it landed;
- then with what became of it: the answer's state, `dropped` when the agent refused it, and each later `AgentEvent.inputState` (`inputStateArrived`). A send that may have landed stays without a state.

A row without a state stays so across restarts: the last run may have died after the broker took the line, so the message may be in the conversation. After a restart, a session that re-attaches settles such rows against its journal replay (`settleReplayed`, called from `HostEngine+DriveEvents.swift` for an `inputState` the replay gate holds back): a replayed `inputState(.delivered)` for a row of that session that has no state, or is `queued`, and that this run does not track, stores `delivered`. Clients are told nothing then. Any other replayed state settles nothing, and a row the replay does not settle stays without a state. A `clientId` this run does not track is looked up there before anything is sent (`storedRepeat`): a known state is answered with that `inputState`, no state with `mayNotHaveBeenSent`, another session's id with `dropped` and "invalid message". Nothing is sent again. A store that cannot be read or written is logged and the message is sent: within one run `RecentInputs` still guards it.

### Input states, taking back and interrupting

- `AgentEvent.inputState` updates the tracked message and goes to the `ClientOutbox` of the connection that sent it, or repeated it and is still open, and to no other (`inputStateArrived`).
- `cancelInput` is always answered: `dropped` for an id the engine does not track or already dropped, and when the session has no live agent any more; `delivered` for one already taken. Otherwise `AgentSession.cancelInput` decides: `dropped` when it took the message back, `delivered` when it refused or failed (unless a drop arrived meanwhile).
- `interrupt` first goes through `terminalInterruptRefusal` (a session in a terminal is refused). Then `interruptTurn` expires the session's pending decisions and calls `AgentSession.interrupt` on the live agent. A session without one answers "no turn is running" (`noTurnReason`); nothing is started for it.
- Every structured request refuses a session open in a terminal through `HostEngine.driveRefusal(for:)`.

### Commands: `runCommand`

- **Presence first.** `presenceStatement` (`HostEngine+Presence.swift`) asks the driver's own table, `ClaudeParity.needsPresence` or `CodexParity.needsPresence` (`HostEngine.commandNeedsPresence`), before anything runs. A laptop then needs a proof of `PresenceStatement.command(sessionId:command:)`, bound to the whole command. `CommandEngineTests.presenceIsCheckedBeforeEveryCommandRuns` fails if the check is removed.
- **The asking client only.** The output is the reply: `commandOutput(sessionId:command:output:requestId:)`, with the request's own `requestId`. No other client sees it.
- **The host's own commands:**
  - `export`: the first export also writes `.octopod/.gitignore` with `*` (an existing one is kept). `SessionExport` renders the timeline (`TimelineService.items(of:)`) to Markdown, every string through `TextSanitizer`, cut at 4 MiB. It writes `<project>/.octopod/exports/<UTC date>-<first 8 of the id>.md` (`SessionExport.exportsFolder`), making each folder with `mkdirat` and opening it with `O_NOFOLLOW`; the file is new (`O_EXCL`), written by `SessionExport.writeAll`. The folder is always the session's `projectPath`, never its worktree: `git worktree remove` deletes ignored files, so an export there would go when the session ends. Files left in a worktree's `.octopod/exports` (by an earlier build, or an agent) are moved to the project before the worktree is removed (`SessionExport.rescue`, see [Git and review](git-and-review.md)). A symlink or a file on the way refuses it. The answer is `text("Exported to .octopod/exports/<name>.md in the project folder")`.
  - `addDirectory` (Claude): the folder's real path must be an existing folder that is not `/`, `/Users`, `/Volumes`, `/private`, `/private/var`, `/var`, `/tmp`, `/opt`, the home folder or a parent of it, not in or under `/System`, `/Library`, `/Applications`, `/bin`, `/sbin`, `/usr`, `/etc`, `/private/etc`, `/dev` or `/cores`, not in or under the home's `.claude`, `.codex`, `.ssh` or `Library` (`privateHomeFolders`), Octopod's data folder or its upload folder, and not in another user's home (`isOtherUsersHome`). Only between turns, at most 16 per session. The agent is stopped and started again on its conversation with `--add-dir` (`AgentLaunchSpec.extraDirectories`). The folders are kept in memory for the host's run.
  - `fork` (Codex): off for now (ruling, until Z1 confirms a forked thread can be unloaded from the process that made it): answered "Fork is not available for Codex yet." (`codexForkUnavailable`, code `unavailable`). The code stays behind `ComposeState.codexForkEnabled`: when on, the driver's `thread/fork` answers `forked(conversationId:)`. The engine starts a new session that resumes that thread (`launchResumed`) and records its parent (`ComposeState.forkedFrom`). A thread another session holds is refused. Claude's fork at a message is not offered yet (spec §13): its driver answers `unsupported`.
- Every other command is `AgentSession.perform` on the session's agent, started first when it has none.
- A failure: the palette hint, "This needs the agent's own terminal: use Open in terminal." for `unsupported`, else `AgentFailure.message`. The host's own refusals use fixed words.

### Modes: `setSessionMode`

- A switch that is not to a narrower mode (`PermissionMode.breadth`: plan, rules, accept edits, bypass) needs a laptop's proof of `PresenceStatement.setMode(sessionId:mode:)` (`modeStatement`).
- One switch per session at a time (`ComposeState.modeSwitches`); a second one meanwhile is refused with "session is busy". The presence check and the first read of the session run without a suspension in between.
- A live agent is told with `AgentSession.apply(.mode)`. The mode is stored only after it agreed (`storeMode`), onto the session as it is read again then: only `permissionMode` changes, the status and background work that changed meanwhile are kept, and a session ended meanwhile is not written back. Claude refuses to enter bypass unless launched in it (`unsupported`): between turns only ("Wait for the turn to end first." otherwise), the engine stops the agent, starts it again on its conversation in bypass, and stores the mode once that start succeeded.
- A store that cannot read the session when the presence statement is made asks a laptop for a proof (`modeStatement`); so does a `runCommand` whose session's agent cannot be read.
- A session without a live agent only stores the mode.
- Every refusal ends with "(session <id>)", so a client that reads errors as text puts back exactly that switch.

### File search

`searchFiles` asks `AgentSession.searchFiles` of the session's live agent and answers `fileMatches` with at most 200 matches. A session without a live agent is searched by the host itself (`FileSearch`, off the actor): no agent is started for it. The walk looks at most at 20 000 entries, 8 folders deep, skips hidden entries and build folders (`node_modules`, `.build`, …), follows no symlink, and matches paths that contain the query, letters folded; a folder ends with `/`. A query over 256 bytes or with control characters is refused. Each client may search 20 times in a rolling second; past that the answer is "slow down". Past 64 clients, those that did not search in the last second are forgotten.

### Catalog

`AgentEvent.catalog` and `.mcp` are kept per session and broadcast as `sessionCatalog`. `HostEngine.checked`:

- sets the catalog's `sessionId` to the session's own;
- keeps each name once, the first row with it;
- lets a row the agent's files define (`custom`, `skill`, or an unknown source) through only as `passthrough`, never with a name or alias of a built-in or Octopod row;
- caps commands at 512, agents and apps at 512 names of up to 128 bytes with no control or format character, models at 64 (ids and efforts that can be passed as they are, labels cleaned) and MCP servers at 128.

MCP servers reported after the catalog replace its list. The same catalog again is not broadcast. A new subscriber gets every live session's catalog after its snapshot (`lifecycleGreeting`). A session is announced before its agent starts, so its catalog never arrives first.

`SessionCatalog.apps` carries Codex's apps for the `@` picker. The Codex driver does not read `app/list` yet: no recorded reply shape exists, so it is a Z1 check.

### Usage

- `AgentEvent.limits` is kept per agent (`limits`). A window's `usedPercent` is 0 to 100 (`UsageWindow` clamps it; a negative or non-finite one is no window). Claude's five-hour (300 minutes) and seven-day (10 080 minutes) windows become `SubscriptionUsage`, rounded to a tenth, and are broadcast as `usage` when they change (`limitsArrived`). A new subscriber gets the last one.
- `codexLimits()` gives Codex's windows (primary, secondary) to the health sample (`HealthSampler.codexLimits`, `HealthMonitor.forHost`). Nil before a Codex session has reported.

### Tests

`Tests/MCHostTests/Engine/ComposeEngineTests.swift`, `CommandEngineTests.swift`, `ModeSwitchEngineTests.swift`, `CatalogEngineTests.swift`, `UsageEngineTests.swift`, `SessionExportTests.swift`, `LifecycleDriveTests.swift`, `Tests/MCHostTests/Drive/UploadImageTests.swift`. They run over `ComposeAgent` (`Tests/MCHostTests/Support/Drive/ComposeAgent.swift`): a driver that records every message, command, setting and search, and answers as the test sets.

## Updating this page

Each change that lands a part of the new engine documents that part here, in the same commit. Describe only what the code does. The design stays in the spec.## Start outcomes and folder trust

CDX1. Host: `Sources/MCHost/Engine/HostEngine+StartOutcome.swift`,
`HostEngine+FolderTrust.swift`; client: `Sources/MCUI/Model/AppModel+StartOutcome.swift`,
`AppModel+FolderTrust.swift`, `Sources/MCUI/Views/NewSessionTrustNote.swift`.

- **A start's answer** (`HostFeature.startOutcomes`). `startSession` and
  `resumeConversation` answer the client that asked with `sessionStarted(sessionId:
  projectPath:)` once the agent runs. A start that fails after its session was stored is
  rolled back as before and answered with `failure(HostError(.failed, reason:))`
  (`HostEngine.startFailure`). `StartFailureReason` comes from the error
  (`startFailureReason`): `untrustedFolder` for `refused(CodexSession.untrustedFolder)`,
  `signInRequired`, `apiKeyInUse`, `unsupportedVersion`, `worktree`, else `agentFailed`. The
  words are fixed, never the agent's: "Codex doesn't trust ~/…, so it refuses Allow
  everything there." (the folder the agent was to run in, with the Studio's home as `~`,
  `FolderTrust.shown`), or "could not start session: " / "could not resume the
  conversation: " and the failure's own message. A client without structured errors gets
  the same words as `error`. `startFork` and a grant's start read the failure's text.
- **Trust in New session** (`HostFeature.folderTrust`). With Codex picked (or a Codex
  conversation highlighted on **Resume**) and a project picked, the client sends
  `readFolderTrust` once per folder while the panel is open (`AppModel.ensureFolderTrust`,
  also from the permissions step's `.task`). `AppModel.newSessionBypassBlock` says why
  **Allow everything** cannot start: `checking`, `untrusted`, `unreadable(reason)`, or
  `worktree` (a new worktree is a folder Codex does not trust). While it is set,
  `submitNewSession` sends nothing and goes to the permissions step. The host answers from
  `CodexTrustProbe.read` ([codex-app-server.md](codex-app-server.md#asking-codex-to-record-trust)).
  Both trust requests are answered in the background (`ClientMessage.answersInBackground`),
  so Interrupt and Send never wait behind a probe. One probe runs and at most three wait
  (`HostEngine.maxTrustWaiting`); a read never takes the last place, kept for Trust; two
  reads of one folder share one probe.
- **The trust action.** **Trust this folder in Codex…** shows `FolderTrust.confirmation`
  ("Codex will record that it trusts ~/…."), built from the host's answer for the same
  `projectPath` that `trustFolder` then sends, with that full path under it.
  `FolderTrust.displayPath` shows the host's `~` form only when it names the same folder and
  `~` stands for a macOS home folder (`/Users/<name>`, `/var/root`); otherwise the full path. From a laptop the client signs
  `PresenceStatement.trustFolder(agent:path:)`; a declined prompt sends nothing. The
  confirmation also shows `FolderTrust.disclosure`. The host refuses a folder that is the
  home, `/` or a system tree, is not its own real path, or lies inside a Git repository
  without being its top level (`HostEngine.recordingRefusal`), and reports any other
  `projects` entry Codex wrote (in `failure`, and in the host log with the cleaned keys); a client shows that report in the note, or once as an info toast when the reading says trusted (`AppModel.applyFolderTrust`). It answers with a new reading; **Allow everything** is allowed only when that reading says
  `trusted`. A reading or recording that failed is shown in the note with **Check again**.
- **The panel waits.** With `startOutcomes`, the panel stays open after **Start session**
  or **Resume** (`newSessionStarting`), keeping the name, the first prompt, the choices and
  the highlighted conversation. `sessionStarted` closes it and opens the session; the
  `sessionUpdated` of a start in flight opens nothing, so a start that fails never leaves an
  ended session with **Resume** on screen. A failure is shown above the buttons
  (`newSessionStartFailure`), not as a toast; `untrustedFolder` reads the trust again and
  goes back to the permissions step. A dropped link ends the wait with
  `AppModel.startLinkLost`. With an older host the panel closes at once and nothing is
  checked, as before.
- **Claude** has no such refusal: `claude -p` asks no folder-trust question and starts in
  every mode, so nothing is checked for it.


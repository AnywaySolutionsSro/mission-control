# Structured sessions — design

Date: 2026-11-29. Status: draft for approval.
Extends `2026-11-27-mission-control-design.md` and `2026-11-28-session-view-design.md`.
Research: `docs/research/2026-11-28-structured-sessions/{claude-stream-json,codex-app-server}.md`.
Plan: `docs/superpowers/plans/2026-11-29-structured-sessions.md`.

**Supersedes** `2026-11-28-session-view-design.md` §4a (agent adapters: TUI in tmux, transcript
tailing, keystrokes, hook relay) and, in the POC spec, §5.3 (tmux session manager), §5.4 (hook
intake) and the "live terminal" parts of §5.2 and §6. Everything else in both specs stands: the
look, the decision store, the rules engine, the supervisor, artifacts, ports, review, git.

Facts below marked **[P]** were probed read-only on this machine on 2026-11-29 (`claude` 2.1.332,
`codex-cli` 0.172.0, `codex app-server generate-json-schema --experimental`, the SDK's `sdk.d.ts`
and the spike's recorded `initialize` reply). Facts marked **[S]** come from the two spikes.
Facts marked **[V]** are not proven yet: the plan's probe task proves them, and each names its
fallback.

## 1. Goal

Octopod drives every session through the agent's structured protocol instead of a TUI in tmux:

- Claude Code: `claude -p` with stream-json on stdin and stdout.
- Codex: one `codex app-server` per session, JSON-RPC over stdio.

One ordered event stream per session replaces transcript tailing, keystrokes, dialog watching,
the hook relay and the status line. The user keeps **every function of the two CLIs** (§9), on
their subscriptions, and can still take any conversation into a real terminal.

## 2. Decisions (user, binding)

1. The tmux engine is replaced outright. No side-by-side mode and no data migration.
2. Claude launch line and handshake as in §4.2. Codex launch and per-turn settings as in §4.3.
3. Octopod never writes folder trust into `~/.codex/config.toml` without the user (§7.3).
4. Sessions die with the app. On relaunch they resume; an in-flight turn shows as interrupted.
5. The live terminal pane becomes "Open in terminal" (§6.9). One driver per conversation, ever.
6. Approvals map onto the existing pending-decision, rules, phone, question and plan UI (§5).
7. Messages while working are injected (Claude) or steered (Codex). Model, effort and mode go
   through RPCs. Usage and limits come from protocol events.
8. The timeline is built from the live stream (§4.5).
9. Everything this makes dead is deleted (§10).
10. **Full CLI parity:** every user-facing function of the Claude Code TUI and the Codex TUI is
    reachable from Octopod, natively, by passthrough, or (only where the function is truly
    TUI-only) through "Open in terminal". §9 is the matrix.

## 3. Architecture

```
 MCUI (client)                     MCHost (in the app on the Studio)
┌──────────────────┐  control    ┌──────────────────────────────────────────────────────┐
│ SessionView      │  socket     │ HostEngine (actor)                                   │
│ Composer, palette│◄──────────► │  ├─ SessionRegistry: sessionId → any AgentSession    │
│ approval cards   │ ClientMsg / │  ├─ event pump: AgentEvent → SessionReducer          │
│ TerminalPane     │ ServerMsg   │  │     → SessionInfo / LiveTimeline / approvals      │
│ (hand-off only)  │             │  ├─ ApprovalBroker → RuleEngine → DecisionRecord     │
└──────────────────┘             │  └─ TerminalHandoff (tmux window, hand-off only)     │
                                 │                                                      │
                                 │ ClaudeSession ─┐                 ┌─ CodexSession     │
                                 │ (stream-json)  ├─ AgentTransport ┤  (JSON-RPC)       │
                                 │                │  SubprocessTransport                │
                                 └────────────────┼─────────────────┼───────────────────┘
                                      claude -p … (own process group)   codex app-server (own group)
```

### 3.1 New code, by layer

| Layer | Where | What |
|---|---|---|
| Contracts | `Sources/MCHost/Drive/` | `AgentSession`, `AgentTransport`, `AgentEvent`, `ApprovalRequest`, `ApprovalAnswer`, `AgentCommand`, `AgentLaunchSpec`, `AgentFailure`, `AgentRuntime` |
| Transport | `Sources/MCHost/Drive/Transport/` | `SubprocessTransport` (`posix_spawn`, own process group), `BoundedLineReader`, `AgentEnvironment` |
| Shared mapping | `Sources/MCHost/Drive/` | `LiveTimeline`, `SessionReducer`, `ApprovalBroker`, `PendingApprovals` |
| Claude driver | `Sources/MCHost/Agents/Claude/Stream/` | `ClaudeLaunch`, `ClaudeWire`, `ClaudeOutbound`, `ClaudeEventMapper`, `ClaudeSession`, `ClaudeCommands`, `ClaudeHistory` |
| Codex driver | `Sources/MCHost/Agents/Codex/AppServer/` | `JSONRPC`, `CodexWire`, `CodexLaunch`, `CodexVersionGate`, `CodexEventMapper`, `CodexSession`, `CodexCommands`, `CodexTrust`, `CodexHistory` |
| Engine | `Sources/MCHost/Engine/` | `SessionRegistry`, `HostEngine+Drive`, `+Approvals`, `+Compose`, `+Commands`, `+Handoff`, `+Usage` |
| Wire | `Sources/MCProtocol/` | `AgentCatalog.swift`, `SessionCommands.swift`, additions to `Models`, `Messages`, `Timeline` |

`HostEngine` keeps its shape: an actor with one extension file per concern. It loses `tmux` as
the engine, `dialogs`, `waiters`, `hookBinary`, `background`, `needsTerminal`, `dialogState` and
`codexHooksSeen`, and gains `registry: SessionRegistry`, `runtime: AgentRuntime` and
`handoff: TerminalHandoff`.

### 3.2 The driver contract

```swift
public protocol AgentSession: Sendable {
    nonisolated var events: AsyncStream<AgentEvent> { get }
    func start() async throws(AgentFailure)
    func send(_ input: AgentInput) async throws(AgentFailure) -> SendReceipt
    func interrupt() async throws(AgentFailure)
    func answer(_ id: AgentRequestID, with answer: ApprovalAnswer) async throws(AgentFailure)
    func apply(_ change: SessionSettingsChange) async throws(AgentFailure)
    func perform(_ command: AgentCommand) async throws(AgentFailure) -> CommandOutput
    func history() async throws(AgentFailure) -> [TimelineItem]
    func stop() async -> AgentExit
}
```

Both drivers are actors. Each owns one `AgentTransport`, one request-correlation table and a
pure mapper. Neither knows `HostEngine`, the store or the UI: they speak `AgentEvent` only, so
each is tested alone against recorded protocol lines.

`AgentEvent` is the whole vocabulary the engine understands:

| Event | Meaning |
|---|---|
| `ready(AgentReady)` | handshake done: conversation id, model, mode, CLI version, account kind |
| `catalog(SessionCatalog)` | commands, skills, agents, models and modes (and again when they change) |
| `turnStarted(id:)` / `turnEnded(TurnEnd)` | `completed`, `interrupted`, `failed(kind, message)` |
| `item(TimelineItem)` | a new item, or a replacement for the item with the same id |
| `textDelta(itemId:, text:)` | streamed assistant text |
| `approval(ApprovalRequest)` / `approvalCancelled(AgentRequestID)` | the agent asks; the agent withdrew it |
| `inputState(clientId:, InputState)` | a sent message was `queued`, `delivered` or `dropped` |
| `metrics(SessionMetrics)` | model, context %, list-price cost |
| `limits(AgentLimits)` | subscription windows |
| `background([BackgroundTaskInfo])` | the full set of background work (a level, not an edge) |
| `mcp([McpServerInfo])` | MCP servers and their state |
| `notice(AgentNotice)` | `authRequired`, `compacting`, `compacted`, `modelRerouted`, `warning(text)`, `oversizedLine` |
| `exited(AgentExit)` | the process is gone; always the last event |

### 3.3 The transport

```swift
public protocol AgentTransport: Sendable {
    func start() throws(TransportFailure) -> AsyncStream<TransportEvent>
    func write(_ line: Data) async throws(TransportFailure)
    func closeInput() async
    func stop(grace: Duration) async -> AgentExit
    func identity() async -> ProcessIdentity?
}
```

`SubprocessTransport` is the only real one:

- `posix_spawn` with an argument array, `POSIX_SPAWN_SETPGROUP` (the child leads its own
  group) and `POSIX_SPAWN_CLOEXEC_DEFAULT`, so no descriptor of the app leaks into an agent.
- stdout is read on its own thread by `BoundedLineReader`: a line over **8 MiB** is dropped up
  to its newline and reported as `oversizedLine(bytes:)`. At most 1 024 lines or 32 MiB wait for
  the driver; past that the reader stops reading and the pipe pushes back on the CLI.
- stderr is kept as a 16 KiB tail for the log, redacted by `LogRedaction`.
- `stop(grace:)` closes stdin, waits, sends `SIGTERM` to the **group**, waits, then `SIGKILL`
  to the group. It reports how the process ended.
- `identity()` gives pid, pgid and start time, which the engine stores to find orphans (§6.3).

`AgentEnvironment.scrubbed(_:path:)` builds the child's environment: the app's own, minus every
name starting `CLAUDE` or `ANTHROPIC`, minus `OPENAI_API_KEY`, `CODEX_API_KEY`, `CODEX_HOME`
and `MC_*`, with `PATH` from the login shell (`LoginShellPath`, as today).

## 4. Drivers

### 4.1 Shared rules

- Every inbound line is untrusted. Decoding is tolerant: an unknown message type, method, item
  type or field is skipped (and counted in the log), never fatal. A line that is not JSON is
  dropped. Text reaches `TimelineItem` only through `TextSanitizer` and the existing bounds
  (summary ≤ 200 characters, detail ≤ 4 KiB).
- Outbound messages come from closed Swift enums (`ClaudeOutbound`, `CodexMethod`). A method
  that is not a case cannot be sent. §7.2 lists what is deliberately not a case.
- Every request Octopod sends has a timeout (30 s; none for the turn itself). A timeout fails
  that call with `AgentFailure.timedOut`; it never ends the session.
- The process ending is authoritative. On `exited` the mapper closes every running item as
  failed ("interrupted"), cancels every open approval and ends the turn.

### 4.2 Claude (`ClaudeSession`)

Launch **[S][P]**:

```
claude -p --input-format stream-json --output-format stream-json --verbose
       --include-partial-messages --replay-user-messages
       --permission-prompt-tool stdio --permission-mode <mode>
       (--session-id <uuid> | --resume <id>) [--model <m>] [--effort <e>] [--add-dir <d>…]
       [--allow-dangerously-skip-permissions]        # bypass sessions only (R3)
```

- No `--settings`, no hooks of ours, no status line. The user's own hooks, MCP servers,
  plugins and skills load as in their terminal.
- `initialize` is sent first. Its reply gives commands (with `builtin`, `argumentHint`,
  `aliases`), agents, models with `supportedEffortLevels`, the account's subscription type and
  the CLI version **[P]**. The reply's `account.email` and `organization` are dropped at the
  decoder and never stored, logged or sent to a client.
- Every `system/init` must say `apiKeySource: "none"`. Anything else stops the session with
  `AgentFailure.apiKeyInUse` ("this session would bill an API key").
- Turns are tracked by `system/init` and `result`, never by "one message, one result": a
  finished background task starts a turn by itself **[S]**.

Mapping:

| Stream | AgentEvent |
|---|---|
| `system/init` | `turnStarted`, `ready` (first) or `metrics` (model changed), `mcp` |
| `stream_event` text deltas | `textDelta` on the item of that message block |
| `assistant` text block | `item(.assistantText)`, id = message uuid + block index |
| `assistant` `tool_use` | `item(.toolCall running)`, keyed by `toolu_…`; `TaskCreate`/`TaskUpdate`/`TodoWrite` → `item(.plan)` |
| `user` `tool_result` | the same tool call `succeeded`/`failed`, duration, +/- lines, `userModified` |
| `user` replay (ours) + `command_lifecycle` | `item(.userMessage)` and `inputState` |
| `parent_tool_use_id` set | the item carries its parent (subagent work nests under the Task call) |
| `control_request can_use_tool` | `approval(...)`: tool, `AskUserQuestion` → question, `ExitPlanMode` → plan |
| `control_request elicitation` | `approval(.elicitation)` |
| `control_cancel_request` | `approvalCancelled` |
| `background_tasks_changed`, `task_*` | `background([…])` |
| `status: compacting`, `compact_boundary` | `notice(.compacting)`, `notice(.compacted)` + `item(.notice)` |
| `rate_limit_event` | `limits` |
| `result` | `turnEnded`, `metrics` (context from `modelUsage`, cost from `total_cost_usd`) |
| assistant `error: authentication_failed`, `auth_status` | `notice(.authRequired)` |
| `commands_changed` | `catalog` |

Control: `send` writes a `user` line with a `uuid` Octopod chose (mid-turn it is absorbed into
the running turn **[S]**); `interrupt` → `interrupt`; `answer` → `control_response`
(`allow` with optional `updatedInput` / `updatedPermissions`, or `deny` with a message);
`apply` → `set_model`, `set_permission_mode`, `apply_flag_settings {effortLevel}` **[V]**,
`set_max_thinking_tokens`. §9.1 lists the rest.

### 4.3 Codex (`CodexSession`)

Launch: `codex app-server --disable hooks -c check_for_update_on_startup=false` (stdio).
Handshake: `initialize {clientInfo: {name: "octopod", …}, capabilities: {experimentalApi: true}}`,
then `initialized`.

- **Version gate.** Octopod supports one Codex minor: `0.172.x`. `AgentInventory` already reads
  `codex --version`; another minor makes the agent unusable with a reason the UI shows
  ("Octopod supports Codex 0.172; this Mac has 0.180"). `initialize`'s `userAgent` is checked
  again per process.
- **Account.** `account/read` must report `type: "chatgpt"`. Anything else (an API key) stops
  the session with `AgentFailure.apiKeyInUse`.
- **Thread.** New: `thread/start {cwd, sandbox, approvalPolicy, model, config}`. Existing:
  `thread/resume {threadId, excludeTurns: true, sandbox, approvalPolicy, model, config}`. The
  same `config` map is sent on both, every time, because overrides do not persist **[S]**:
  `{"features.hooks": false, "model_reasoning_effort": <effort>}`.
- **Every `turn/start` carries** `collaborationMode`, `approvalPolicy` and `sandboxPolicy`
  (and `model`, `effort`). Plan mode is sticky otherwise **[S]**.
- **Types.** `CodexWire.swift` holds hand-written `Codable` types for only the subset used
  (about 40 types), each with a decode test against a line taken from the generated schema's
  shapes. The schema bundle itself is not vendored; `scripts/codex-schema.sh` regenerates it
  into a scratch folder and prints the diff of the subset when Codex is upgraded.

Mapping:

| Notification / request | AgentEvent |
|---|---|
| `thread/start` or `resume` result | `ready`, `metrics` |
| `turn/started`, `turn/completed` | `turnStarted`, `turnEnded` (and every running item closed) |
| `item/started`, `item/completed` | `item(...)` by `ThreadItem.type`: `userMessage`, `agentMessage`, `commandExecution`, `fileChange`, `mcpToolCall`, `webSearch`, `plan`, `collabAgentToolCall`, `subAgentActivity`, `contextCompaction`, `enteredReviewMode`, `exitedReviewMode`, `imageView`; unknown → skipped |
| `item/agentMessage/delta`, `item/plan/delta` | `textDelta` |
| `item/commandExecution/outputDelta` | the tool call's detail grows (bounded tail) |
| `turn/plan/updated` | `item(.plan)` |
| `turn/diff/updated` | +/- counts on the turn's file changes |
| `item/commandExecution/requestApproval`, `item/fileChange/requestApproval` | `approval(.tool)` |
| `mcpServer/elicitation/request` | `approval(.tool)` when `_meta.codex_approval_kind == "mcp_tool_call"`, else `approval(.elicitation)` |
| `item/tool/requestUserInput` | `approval(.question)` |
| `item/permissions/requestApproval` | `approval(.tool)` flagged `alwaysEscalate` |
| `serverRequest/resolved` | `approvalCancelled` when Octopod had not answered it |
| `thread/tokenUsage/updated` | `metrics` (`last.totalTokens / modelContextWindow`) |
| `account/rateLimits/updated` (+ one `read` at start) | `limits` |
| `mcpServer/startupStatus/updated`, `mcpServerStatus/list` | `mcp` |
| `error` with `codexErrorInfo` | `unauthorized` → `notice(.authRequired)`; `usageLimitExceeded` → `limits` + failed turn |
| `thread/compacted`, `model/rerouted`, `warning`, `configWarning` | `notice(...)` |
| `hook/*`, `deprecationNotice`, realtime, fs, remote-control | skipped |

Other server requests are answered without the user and never allow anything:
`item/tool/call`, `attestation/generate` and `account/chatgptAuthTokens/refresh` get a JSON-RPC
error (Octopod registers no dynamic tools and holds no tokens); the legacy `applyPatchApproval`
and `execCommandApproval` get `denied`.

Control: `send` → `turn/start` when idle, `turn/steer {expectedTurnId}` when a turn runs (a
steer that fails with "no active turn" is retried once as `turn/start`); `interrupt` →
`turn/interrupt`; `answer` → the request's result (`accept` / `acceptForSession` / `decline` /
`cancel`, `{action, content}`, `{answers}`).

### 4.4 Modes

`PermissionMode` gains `plan`. Shift-Tab in the composer cycles the modes the catalog offers.

| Octopod | Claude `--permission-mode` / `set_permission_mode` | Codex per turn |
|---|---|---|
| `rules` | `default` (R2) | `on-request`, `workspaceWrite`, mode `default` |
| `acceptEdits` | `acceptEdits` | `on-request`, `workspaceWrite`, mode `default` |
| `plan` | `plan` | `on-request`, `readOnly`, mode `plan` |
| `bypass` | `bypassPermissions` (launch flag, R3) | `never`, `workspaceWrite`, mode `default` |

An untrusted Codex folder caps the sandbox at `readOnly` in every mode (§7.3).

### 4.5 Timeline and history

The live timeline is the event stream. `LiveTimeline` (one per session, owned by
`TimelineService`) applies `item` and `textDelta` to the existing bounded `TimelineStore`,
coalesces deltas (a growing item is pushed to watchers at most every 100 ms) and closes running
items when a turn or the process ends. `watchTimeline` / `timeline(items, reset)` are unchanged
on the wire.

`TimelineItem.Kind` gains `notice(text:)` (interrupted, compacted, resumed, handed to the
terminal). `ToolCall` gains `parentToolUseId: String?` and `userModified: Bool?`. Older clients
read the new kind as `.unknown` and skip it.

History, for a conversation Octopod did not just drive (after a relaunch, after a terminal
hand-off, a resumed conversation):

- **Claude: the transcript parser stays**, as a one-shot reader. `claude -p --resume` does not
  replay earlier messages and the protocol has no history call. `ClaudeHistory.read` runs the
  existing `ClaudeTranscriptParser` once over `~/.claude/projects/<slug>/<id>.jsonl` (bounded,
  through `TranscriptTailer.poll`) and seeds the store before the live stream continues. The
  polling loop, `BackgroundTaskWatch` and the turn-end reconciler go.
- **Codex: the rollout parser goes.** `thread/resume {excludeTurns: true}` then
  `thread/turns/list` (full items, paged) returns typed `ThreadItem`s, which the live mapper
  already turns into timeline items. One mapper serves both. A crashed turn comes back
  `completed` with only its user message **[S]**; the engine knows it was interrupted (§6.3)
  and adds the notice itself.

## 5. Approvals

`ApprovalBroker` is pure: `(ApprovalRequest, SessionInfo, RuleEngine) → Disposition`.

| Request | Disposition |
|---|---|
| Tool (Claude `can_use_tool`; Codex command, file change, MCP tool) | the rules engine, exactly as today: `allow(rule)` answers at once and is recorded in "Decided for you"; `escalate` and `undecided` become a pending `DecisionRecord` |
| Codex MCP tool in a `bypass` session | answered `accept`, recorded as rule `bypass-mode` (today's `bypassAllows`) |
| `AskUserQuestion`, Codex `requestUserInput` | always a pending question (`DecisionRecord.question`), never the rules' or a mode's to answer |
| `ExitPlanMode` | a pending decision with `DecisionRecord.plan` (the plan as Markdown source); Approve allows, optionally switching the mode; Deny sends the user's note |
| Elicitation (form or URL) | a pending decision with `DecisionRecord.form`; flat schemas (text, number, boolean, choice) only; anything else is declined with a notice |
| Codex `item/permissions/requestApproval` | always pending, never rule-allowed |
| A request Octopod cannot decode or show in full | pending, **deny only** (as `detailTruncated` today) |

Rules for the path:

- A pending decision is answered by `decide` / `answerQuestion` from a client or the phone.
  `HostEngine+Approvals` then calls `session.answer`. `DecisionWaiters`, the hook connection and
  the grace period are gone: the request lives exactly as long as the agent process.
- **Fail safe.** No error allows. A store failure, an announce failure or an unknown request id
  leaves the request unanswered (the agent waits) or denies it. `allow` is only ever sent for a
  rule's allow or an explicit user decision.
- **Interrupt cancels.** `approvalCancelled`, a turn ending and the process ending each expire
  the pending record ("cancelled: the turn was interrupted"). A late answer is refused with
  "unknown decision".
- **Scope.** `decide` gains `scope: .once | .session`. `.session` is offered only when the agent
  offered it: Codex `acceptForSession`; Claude a `permission_suggestions` entry whose
  destination is `session`. Suggestions that would write a settings file are never echoed back,
  and Codex's `acceptWithExecpolicyAmendment` and `applyNetworkPolicyAmendment` are never sent
  (both persist rules in `~/.codex`).
- **Edits.** Octopod sends `updatedInput` only for a question's answers. When the stream reports
  `userModified`, the tool capsule shows an "edited" chip.
- **Phone.** `PhoneApprovals` is unchanged. "The hook ran inside the checkout" becomes "the
  request's working directory is inside the checkout": Codex gives `cwd`; Claude's comes from
  the session's last `system/init`. No known cwd means deny-only from the phone.
- **The supervisor never answers an approval.** It has no path to `session.answer`.

## 6. Lifecycle

| # | Moment | What happens |
|---|---|---|
| 6.1 | **Start** | Validate as today (scanned project, model, effort, title, isolation, presence). Store the session and its launch record, spawn the transport, `start()`. `ready` binds the conversation id. A prompt, if any, is the first `send`. A start failure rolls the session back. |
| 6.2 | **Idle sessions and the app** | An idle session keeps its process until the app quits. Quitting runs `HostEngine.shutdownSessions()`: interrupt, close stdin, then the transport's escalation, all in parallel, bounded at 10 s. |
| 6.3 | **Relaunch** | `recoverSessions` first kills surviving process groups of the last run (stored pid, pgid and start time must all match a live process whose executable is the agent's). A session that was `working` or `waitingOnMe` becomes `interrupted`, with a timeline notice; its pending decisions expire. Idle sessions stay idle with no process. A process is spawned on the first `send`, `resumeSession`, or (when `ResilienceConfig.autoResume` is on) at start for interrupted ones. History is seeded per §4.5. |
| 6.4 | **Interrupt** | `interrupt()`. The turn ends `interrupted`; open approvals are cancelled; running items close. Claude answers `still_queued`; unsent messages show `dropped`. |
| 6.5 | **End** | `retire`: `stop()`, expire decisions, remove the session (worktree, attachments, timeline) as today. |
| 6.6 | **Crash** | `exited` with `crashed`: status `errored`, notice with the stderr tail's last line (sanitized), pending decisions expired. "Resume" starts a new process on the same conversation. Three crashes within a minute stop automatic resuming. |
| 6.7 | **Auth expiry** | `notice(.authRequired)` flags `needsLogin` for the agent (existing `SessionLifecycleState`). Codex signs in through `account/login/start` (the URL goes to the existing sign-in sheet; `account/login/completed` clears the flag). Claude signs in with `claude auth login` in a terminal window (§9.3); the inventory's `claude auth status` poll clears the flag. |
| 6.8 | **MCP needs auth** | `mcp` events carry each server's state. A `needs-auth` / `notLoggedIn` server shows in the MCP panel and as a header chip. Codex: "Sign in" runs `mcpServer/oauth/login` and shows the URL. Claude: "Sign in in terminal" (§9.3). |
| 6.9 | **Hand-off to a terminal** | See below. |
| 6.10 | **Usage limit** | `limits` with a rejected window: the turn fails with a banner naming the reset time. Nothing retries by itself. |

### 6.9 Terminal hand-off

A session is in exactly one drive state, stored with it: `structured` or `terminal`
(`SessionInfo.drive`).

**Open in terminal** (`ClientMessage.openInTerminal`): refused while a turn runs unless the user
confirmed the interrupt. The host stops the structured process and waits for `exited`; only
then does it start `claude --resume <id>` or `codex resume <threadId>` in a window of the app's
own tmux server and set `drive = terminal`. The client shows `TerminalPane` on that window; the
composer is replaced by "This conversation is open in a terminal · Return to Octopod".

**Return** (`ClientMessage.returnFromTerminal`, or the terminal's agent exiting, which the
existing reconcile tick sees): the host kills the tmux window, waits until tmux reports it
gone, sets `drive = structured`, re-seeds history and resumes structured on the next input.

**The invariant** is enforced in one place, `TerminalHandoff`: starting a transport is refused
while tmux has the session's window, and starting the window is refused while the registry
holds a live transport for the session. Both checks ask the real owner (tmux `list`, the
registry), not a cached flag.

Why a tmux window and not Terminal.app (R1): the user is usually on a laptop, and the Studio's
Terminal.app cannot be shown there. The app's tmux server is already reachable from the laptop
through `mc-relay`, which allows exactly `tmux attach` to one named session, and `TerminalPane`
already renders it. `TmuxLockdown` therefore stays: with the restricted key, tmux's own key
bindings are what stops a terminal from becoming a shell.

## 7. Security model

### 7.1 Principles

- **The CLIs' output is untrusted input.** Bounded lines, bounded queues, tolerant decoding,
  sanitized text, no markup interpretation (unchanged rendering rules of the session-view spec).
- **Approvals only through the protocol**, only for a request id the live process sent, only to
  the session that asked, once.
- **Hard rules stay code.** The always-escalate set cannot be allowed by a mode, a suggestion,
  the phone outside its scope, or the supervisor.
- **Subscriptions only.** API-key variables are stripped; each driver verifies the account kind
  and refuses to run turns otherwise. The supervisor's own key path is separate and unchanged.
- **Process hygiene.** Argument arrays only; own process group; no inherited descriptors;
  orphans are killed by verified identity, never by name or bare pid.
- **Presence.** From a laptop, `openInTerminal`, switching a session to `bypass` and
  `startSession` need a presence proof (`HostEngine+Presence`).
- **Privacy.** Account email and organisation never leave the decoder. Logs carry ids and
  counts, never message text, tool input or secrets. A secret answer (Codex `isSecret`) is
  passed to the agent and never stored or logged.

### 7.2 What Octopod never sends

| Never sent | Why |
|---|---|
| Claude `update_settings`; `updatedPermissions` with a `userSettings`, `projectSettings` or `localSettings` destination | writes the user's or the project's settings files |
| Claude `--dangerously-skip-permissions` | bypass is an explicit mode, not a blanket flag |
| Codex `config/value/write`, `config/batchWrite`, `skills/config/write`, `modelProvider/*/write`, `experimentalFeature/enablement/set`, `plugin/install`, `plugin/uninstall`, `marketplace/*`, `account/logout`, `memory/reset` | write the user's global Codex state |
| Codex `thread/shellCommand`, `command/exec`, `process/spawn`, `fs/writeFile`, `fs/remove`, `fs/copy`, `fs/createDirectory` | run or write outside the agent's sandbox and approvals |
| Codex `acceptWithExecpolicyAmendment`, `applyNetworkPolicyAmendment` | persist approval rules in `~/.codex` |
| `CODEX_HOME`, `--dangerously-bypass-hook-trust`, any answer to a trust or hook-review question | decisions 3 and "never auto-answered" |

A test per driver asserts that none of these strings can be produced by the outbound encoders.

### 7.3 Codex folder trust

Observed **[S]**: `thread/start` with `sandbox: "workspace-write"` in a folder Codex does not
trust wrote `trust_level = "trusted"` for it into `~/.codex/config.toml`. A `read-only` start in
the same folder did not. The generated schema has no trust parameter on any thread or turn
request **[P]**, and a `-c projects."…".trust_level` override did not help the TUI **[S]**.
No isolation approach is proven, so:

**Policy (ships in v1).** `CodexTrust.level(cwd:)` reads, never writes, whether the folder (or a
parent) is trusted: through `config/read` **[V]**, else a bounded line scan of
`~/.codex/config.toml` for the `[projects."<path>"]` table.

- **Trusted folder:** normal modes (§4.4).
- **Untrusted folder:** `thread/start`, `thread/resume` and every turn use `read-only` +
  `on-request`. The agent can read; every write or command arrives as an approval. The session
  shows a banner: "Codex doesn't trust this folder yet. It asks before every change. To trust
  it, open the session in a terminal and answer Codex's own question." Trust is granted only
  there, by the user. `bypass` is refused for an untrusted folder.

**To prove (plan task P0).** In a throwaway, empty `CODEX_HOME` with no credentials and no
model turn (a probe-only use; never the product), check whether (a) a `read-only` start writes
nothing, (b) a `workspace-write` start reproduces the write, (c) `read-only` at start plus a
`workspaceWrite` `sandboxPolicy` afterwards (`thread/settings/update`) writes nothing, and
(d) a `config` override keeps (b) from writing. If (c) or (d) holds, untrusted folders may use
`workspaceWrite` per turn and the banner softens. If (a) fails, Codex sessions in untrusted
folders are refused with the same "trust it in a terminal" message. A unit test fixes the
shipped policy: for an untrusted folder no encoder emits anything but `read-only` / `readOnly`.

Claude: `-p` skips Claude's trust dialog **[P]**. Octopod starts sessions only in projects under
the sources the user added in Settings, which is the user's statement of trust for headless
runs. The dialog still appears, for the user, in a terminal hand-off (§12, risk 6).

### 7.4 Tests

No test touches the real app data, `~/.claude`, `~/.codex` or the `mission-control` tmux
server. Drivers are tested with `ScriptedTransport` replaying `.agentscript` fixtures (plan,
task F3); the transport with throwaway `/bin/sh` scripts in temp folders; the engine with a
scripted `AgentRuntime`. A guard test fails if any test's launch spec names the real home.
Live smoke tests need `OCTOPOD_LIVE=1`, are not part of `scripts/check.sh`, and never run a
`workspace-write` thread.

## 8. UI changes

Builds on the layered-glass session view; nothing about the look changes.

- **Header:** the Conversation / Terminal toggle goes. "Open in terminal" (⌘T) moves into the
  session's More menu and asks before it interrupts. Chips: agent, model, mode, context %, and
  when relevant "MCP needs sign-in", "Untrusted folder", "Login required".
- **Conversation:** assistant text streams. Tool capsules nest subagent work, show "edited",
  and close as "interrupted" when a turn dies. Notices are thin centred rows.
- **Composer:** Return sends whether or not the agent is working. A message sent mid-turn shows
  a small "delivered into the current step" state from `inputState`, or "dropped" after an
  interrupt (with "Send again"). `QueuedMessages`, the queued bubble and "Send now" go.
  Shift-Tab cycles the mode. The model and effort menus list what the catalog reports and apply
  at once (no restart, except Claude bypass, R3).
- **Command palette** (`/`, ⌘K): fed by `sessionCatalog`. Sections: Octopod actions (native
  rows of §9), the agent's commands, skills, agents. Each row says what it does; rows that need
  a terminal say so. Unknown `/text` is sent as typed.
- **@-mention picker** (`@`): files from the agent's own search, then agents (Claude) and
  skills/apps (Codex). Accepting inserts a mention chip.
- **Approval cards:** plan card (rendered plan, Approve / Approve and accept edits / Keep
  planning with a note), scope control ("this time" / "for this session") when offered, form
  card for elicitations, secure field for secret answers. Safety rules as today: full detail
  before Approve; truncated or unreadable requests are deny-only.
- **Panels** (session More menu and palette): MCP servers, Context, Usage and limits,
  Background work (with Stop), Permission rules (read-only), Hooks (read-only), Memory files
  (read-only), Rewind / Fork, Review.
- **Terminal state:** `TerminalPane` plus the "Return to Octopod" bar.
- **Settings › Agents:** the supported Codex version and what is installed; "Trust questions
  are answered in a terminal".
- Removed: `NeedsTerminalBar`, the trust card, the queued bubble, "Send now", the
  "timeline unavailable → terminal" empty state.

Wire additions (`MCProtocol`, protocol version 3, feature `structuredSessions`):

- `ClientMessage`: `runCommand(sessionId:command:proof:)`, `setSessionMode(sessionId:mode:proof:)`,
  `searchFiles(sessionId:query:requestId:)`, `openInTerminal(sessionId:interrupt:proof:)`,
  `returnFromTerminal(sessionId:)`, `cancelInput(sessionId:clientId:)`; `sendText` gains
  `clientId` and `mentions`; `decide` gains `scope` and `form`.
- `ServerMessage`: `sessionCatalog(SessionCatalog)`, `fileMatches(sessionId:requestId:items:)`,
  `commandOutput(sessionId:CommandOutput)`, `inputState(sessionId:clientId:state:)`.
- Removed: `ClientMessage.sendNow`, `.answerTrustPrompt`, `.submitLoginCode`; `HookKind`,
  `HookEnvelope`, `HookReply`.

## 9. Parity matrix

Status: **native** (Octopod UI over a protocol call), **passthrough** (the text is sent to the
agent, which runs it; the result arrives in the stream), **terminal** ("Open in terminal", with
the reason it cannot be otherwise), **n/a** (it only changes how the TUI itself draws or is
removed in the supported version; nothing to offer).

Sources: `claude --help`, the recorded `initialize` reply (259 commands and skills, 2.1.332),
`sdk.d.ts` control requests, `codex --help`, the generated app-server schema (189 client
methods, 10 server requests, 87 notifications, 0.172.0). Codex's TUI does not publish its
built-in slash list through app-server; the Codex rows come from the TUI's known set and task X4
checks them against the binary and records any difference in this table.

### 9.1 Claude Code

| Function | Mechanism | Octopod surface | Status |
|---|---|---|---|
| Prompt, multi-line, history | `user` line | composer | native |
| Message while working | `user` line mid-turn, `command_lifecycle`, `cancel_async_message` | composer, delivered/dropped state, cancel | native |
| Esc interrupt | `interrupt` | Interrupt button, ⌘. | native |
| Shift-Tab mode cycle, `/plan` | `set_permission_mode` | mode chip, ⇧⇥ | native |
| Bypass mode | launch flag + mode (R3) | mode chip (restarts the process once) | native |
| Permission prompts, "always allow" | `can_use_tool`, session-scope suggestions | approval card, scope | native |
| `AskUserQuestion` | `can_use_tool` + `updatedInput` | question card | native |
| Plan approval (`ExitPlanMode`) | `can_use_tool` | plan card | native |
| MCP elicitation | `elicitation` | form card | native |
| Todo / plan display, `/todos` | `TaskCreate`/`TaskUpdate`/`TodoWrite` calls | Now card | native |
| `/model` | `set_model`, `initialize.models` | model chip | native |
| `/effort`, thinking toggle | `apply_flag_settings`, `set_max_thinking_tokens` | effort menu | native |
| `/compact [instructions]`, auto-compact | text; `status`, `compact_boundary` | palette, notice | passthrough |
| `/clear` | text; the next `system/init` carries the new conversation id | palette ("New conversation") | passthrough |
| `/resume`, `--continue` | `--resume <id>` | New Session › Resume, ended-session Resume | native |
| `/rewind`, Esc-Esc (code) | `rewind_files {user_message_id, dry_run}` | "Rewind files to here" with a dry-run preview | native |
| `/rewind`, Esc-Esc (conversation), fork | relaunch `--resume <id> --fork-session` at a message **[V]** | "Fork from here" → new session | native; if the flag is absent: terminal (the picker is TUI-only) |
| `/context` | `get_context_usage` | Context panel | native |
| `/usage`, `/cost`, `/stats` | `get_usage`, `get_session_cost`, `rate_limit_event`, `result` | Usage panel, dashboard | native |
| `/status` | `initialize`, `system/init`, `get_settings` | Session info | native |
| `/mcp` list, reconnect, enable/disable | `mcp_status`, `mcp_reconnect`, `mcp_toggle` | MCP panel | native |
| MCP server sign-in (OAuth) | none in the stream | MCP panel → terminal | terminal: the browser flow and its callback are driven only by the TUI's `/mcp` |
| `/permissions` (view) | `list_permission_rules` | Permission rules panel | native |
| `/permissions` (edit files) | would need `update_settings` | panel → terminal | terminal: it writes the user's settings files, which Octopod never does |
| `/hooks` | `get_hooks_listing` | Hooks panel | native |
| `/memory` (view), CLAUDE.md loading | known memory paths; loaded by the CLI | Memory panel (review file reader) | native |
| `/memory` (edit in `$EDITOR`) | — | panel → terminal | terminal: it opens the user's editor in the TTY |
| `/init`, `/review`, `/security-review`, `/ultrareview`, `/simplify`, `/batch`, `/loop`, `/schedule`, `/goal`, `/recap`, `/insights`, `/advisor`, `/autocompact`, `/fast`, `/output-style`, `/debug`, `/run`, `/import`, `/agents`, `/list-agents`, `/config key=value`, `/doctor` (the in-session check) | text, as listed by `initialize.commands` | palette | passthrough |
| User, project and plugin commands; skills | `initialize.commands`, `commands_changed` | palette | passthrough |
| `/reload-plugins`, reload skills | `reload_plugins`, `reload_skills` | palette | native |
| `/add-dir` | relaunch with `--add-dir` + `--resume` | Session info › Folders | native |
| `/rename` | `rename_session` + `renameSession` | title field | native |
| `/export` | the host renders the timeline to Markdown | More › Export (an artifact) | native |
| `/help` | the catalog | palette | native |
| `/exit` | `stop()` | End session | native |
| `@file` mention | `file_suggestions {query}` | mention picker | native |
| `@agent` mention | `initialize.agents` | mention picker | native |
| Image paste / attach | `user` content blocks (`image`) | existing attachments | native |
| Background tasks, `/tasks` | `background_tasks_changed`, `task_*`, `stop_task`, `get_task_output` | Background work (Stop, output) | native |
| Subagents | `task_started local_agent`, `parent_tool_use_id` | nested capsules | native |
| Diff / review views | tool results, existing Review | capsule diff, Review | native |
| Transcript view (ctrl-o, ctrl-r) | the stream | conversation | native |
| Usage-limit and overage notices | `rate_limit_event` | banner | native |
| Update the CLI | `updateAgent` (existing) | Settings › Agents | native |
| `/login`, `/logout` | `claude auth login` / `logout` | sign-in sheet → terminal window | terminal: interactive OAuth in a TTY |
| `/plugin` (browse, install) | — | → terminal | terminal: interactive marketplace; installs change the user's configuration |
| `/sandbox`, `/privacy-settings`, `/install-github-app`, `/feedback` | — | → terminal | terminal: interactive forms that write account or user settings |
| `!` shell mode | — | → terminal | terminal: a local shell outside the agent; Octopod offers no remote shell (POC spec §4) |
| The interactive `/doctor` fixer, `claude doctor` | — | → terminal | terminal: interactive diagnosis of the install |
| `/color`, `/focus`, `/vim`, `/theme`, `/terminal-setup`, `/statusline`, `/keybindings`, `/ide` | — | — | n/a: TUI drawing and key handling only |

### 9.2 Codex

| Function | Mechanism | Octopod surface | Status |
|---|---|---|---|
| Prompt | `turn/start` | composer | native |
| Message while working (steer) | `turn/steer` | composer | native |
| Queue for the next turn | `thread/queue/add`, `list`, `delete` | composer ⌥Return, queued chips | native |
| Esc interrupt | `turn/interrupt` | Interrupt, ⌘. | native |
| Shift-Tab (plan / default) | `collaborationMode` per turn, `collaborationMode/list` | mode chip, ⇧⇥ | native |
| `/approvals`, `/permissions`, sandbox | `approvalPolicy` + `sandboxPolicy` per turn | mode chip | native |
| Command, patch and MCP approvals; "for session" | approval requests, `acceptForSession` | approval card, scope | native |
| "Approve for prefix", network rule | amendment decisions | not offered | n/a here → terminal: they persist rules in `~/.codex` |
| `request_user_input` | `item/tool/requestUserInput` | question card | native |
| MCP elicitation | `mcpServer/elicitation/request` | form card | native |
| Plan display | `turn/plan/updated`, `plan` item | Now card | native |
| `/model`, effort, `/fast` | `model/list`; `model`, `effort`, `serviceTier` per turn | model and effort menus | native |
| `/personality` | deprecated in 0.172 | — | n/a |
| `/compact` | `thread/compact/start`, `thread/compacted` | palette, notice | native |
| `/new`, `/clear` | `thread/start` in the same session | palette | native |
| `/resume` | `thread/resume` | New Session › Resume | native |
| `/fork` | `thread/fork {lastTurnId}` | "Fork from here" → new session | native |
| Esc-Esc backtrack | `thread/revert {beforeTurnId}` | "Rewind conversation to here" (files are not reverted: Codex removed undo) | native |
| `/undo` | removed in 0.172 | — | n/a |
| `/rename`, `/title` | `thread/name/set` | title field | native |
| `/review` | `review/start {target}` | palette → target picker | native |
| `/diff` | `turn/diff/updated`, existing Review | Review | native |
| `/status` | thread response, token usage, `account/read` (plan type only) | Session info | native |
| `/usage`, limits | `account/rateLimits/read`, `updated` | Usage panel, dashboard | native |
| `/mcp` | `mcpServerStatus/list`, `config/mcpServer/reload` | MCP panel | native |
| MCP server sign-in | `mcpServer/oauth/login`, `oauthLogin/completed` | MCP panel; the URL opens on the laptop, the callback rides the existing sign-in forward | native |
| `/init` | Codex's own canned prompt, sent as a turn | palette | passthrough |
| `/mention`, `@file` | `fuzzyFileSearch`, `UserInput.mention` | mention picker | native |
| `$skill`, `/skills` | `skills/list`, `UserInput.skill` | palette, mention picker | native |
| `/apps`, connector mentions | `app/list`, mention | mention picker | native |
| `/plugins` (list) | `plugin/list` | palette | native |
| `/plugins`, `/apps` (install, manage) | — | → terminal | terminal: installs write the user's Codex configuration |
| Image paste / attach | `UserInput.localImage` | existing attachments | native |
| Background terminals (`/ps`, `/clean`, `/stop`) | `thread/backgroundTerminals/list`, `terminate`, `clean` | Background work | native |
| Subagents | `collabAgentToolCall`, `subAgentActivity` | nested capsules | native |
| Agent command center (`/agent`, `codex agents`) | — | → terminal | terminal: a multi-thread TUI screen (follow-up: a native view) |
| `/goal` | `thread/goal/set`, `get`, `clear` | palette, Now card | native |
| `/memories` | `thread/memoryMode/set`, `memory/status` | Session info | native |
| AGENTS.md loading | by Codex; `instructionSources` | Session info | native |
| `/hooks` | `hooks/list` (hooks are off for Octopod threads) | Hooks panel (read-only) | native |
| `/side`, `/btw` | — | Fork is the equivalent | terminal: the side-conversation overlay is TUI-only |
| `/copy`, transcript view | the stream | conversation | native |
| Login | `account/login/start`, `completed`, `cancel` | sign-in sheet | native |
| `/logout` | — | → terminal | terminal: it changes the global login for every Codex client |
| `/feedback` | — | → terminal | terminal: interactive log upload |
| `!` shell command | `thread/shellCommand` is unsandboxed | → terminal | terminal: never sent by Octopod (§7.2) |
| Folder-trust and hook-review questions | — | banner → terminal | terminal: only the user may answer them (decision) |
| `/experimental`, `/debug-config` | — | → terminal | terminal: they write global configuration |
| `/theme`, `/statusline`, `/keymap`, `/vim`, `/raw`, `/realtime` | — | — | n/a: TUI drawing, key handling and voice |
| `/quit`, `/exit` | `stop()` | End session | native |
| Update the CLI | `updateAgent` (existing) | Settings › Agents | native |

### 9.3 The terminal fallback, concretely

A "terminal" row opens the session in a terminal (§6.9) with the conversation resumed, or, for
functions that are not about one conversation (sign-in, plugins), a window named for the task
(`login-claude`, as `LoginCoordinator` does today) running the fixed command shown in the row.
The host types nothing into it and reads nothing from it; completion is observed from outside
(`claude auth status`, `mcp_status`, `account/read`).

## 10. What is deleted

Listed file by file in the plan (tasks D1–D3). In summary:

- **Keystrokes and screens:** `KeystrokeQueue`, `ClaudeInputBox`, `IdlePrompt`, `DialogWatcher`,
  `DialogTable`, `CodexDialog`, `ClaudeEffortSlider`, `LoginScreen`, the typing, capture and
  key methods of `TmuxController`, `HostEngine+Dialogs`, `+Trust`, `+Interrupt`, `+Send`.
- **Hook relay:** the `mc-hook` executable, the `MCHookKit` target, `HookIntake`,
  `DecisionWaiters`, `HostEngine+Hooks`, `+CodexHook`, `+Lifecycle`, `WorkerSettings`,
  per-session settings files, the hook socket, `HookKind` / `HookEnvelope` / `HookReply`,
  `HookFields`, `HookReports`.
- **Status line:** `HostEngine+StatusLine`, `MCHookKit/StatusLine`, `StatusReport`.
- **Transcript guesswork:** the tail loop in `TimelineService`, `BackgroundTaskWatch`,
  `ClaudeBackgroundTasks`, `ClaudeTurnEnd`, `HostEngine+TurnReconcile`, the Codex rollout
  parser and its helpers, `CodexLimitsReader`.
- **Launch commands:** `ClaudeCommand`, `CodexCommand`, `LaunchFlags`, `ResumeCommand`,
  `TmuxController+Respawn`, the launch watch and the Codex-hook wait.
- **UI:** `QueuedMessages`, the queued bubble, "Send now", `NeedsTerminalBar`, the trust card,
  the Conversation / Terminal toggle, the static slash lists.

**Kept on purpose:** `TmuxController` (start, kill, list, pane pids, lockdown), `TmuxLockdown`
and `mc-relay`'s tmux mode (the hand-off terminal); `ClaudeTranscriptParser` with its helpers
and `TranscriptTailer` (Claude history); `ConversationIndex` (the Resume list); `ReadinessProbe`
(it checks the Studio, not an agent).

## 11. Rulings

Decisions made while designing. Each: what, why, cost if wrong.

| # | Ruling | Why | Cost if wrong |
|---|---|---|---|
| R1 | The hand-off terminal is a **window in the app's locked tmux server**, not Terminal.app. `TmuxLockdown` and `mc-relay`'s attach stay. | Works from the laptop over the existing restricted SSH key; `TerminalPane` exists; Terminal.app would only work at the Studio. | tmux stays a (small) dependency. Swapping to Terminal.app later touches `TerminalHandoff` and one view. |
| R2 | Claude `rules` mode launches with `--permission-mode default`. | It is what the spike ran and what `set_permission_mode` accepts; `--help` lists `manual` among the choices and not `default` **[P]**. P0 checks which the launcher accepts. | One constant in `ClaudeLaunch`. If only `manual` is accepted, sessions fail to start until it is changed: caught by P0 and the live smoke before merge. |
| R3 | `--allow-dangerously-skip-permissions` is passed **only** when a session starts in `bypass`. Switching an existing session into `bypass` restarts its process with the flag and `--resume`. | A session the user did not make bypass cannot be switched into it by anything in the stream. | A one-second restart on that switch. If the flag is not needed, the restart is merely unnecessary. |
| R4 | Claude history from the **transcript parser** (one-shot); Codex history from **`thread/turns/list`**, rollout parser deleted. | Claude has no history call; Codex returns typed items the live mapper already handles. | Claude: the parser stays a maintenance cost. Codex: if history proves incomplete, restore `CodexRolloutParser` from git (about 550 lines, self-contained). |
| R5 | Codex in an **untrusted folder runs read-only + on-request** until P0 proves a cheaper way; trust is only ever granted by the user in a terminal. | The only behaviour observed not to write the global config. | Untrusted folders feel slow (every write asks). If even read-only writes trust, such sessions are refused. |
| R6 | After a relaunch, processes are spawned **lazily** (first input or Resume), not for every session at start. | Twenty agents starting at login cost memory and subscription context for sessions the user may not touch. | First message after a relaunch waits a second or two for the handshake. |
| R7 | Orphans of a crashed host are **killed at the next start**, by pid + pgid + start time + executable. | Claude finishes its turn after stdin closes **[S]**, with nobody to answer approvals; two drivers must never share a conversation. | A matching-identity mistake would kill an unrelated process; four fields must agree to make that negligible. |
| R8 | `--include-hook-events` is **not** passed. | Hook output is large, untrusted and not something the UI shows; `/hooks` is served by `get_hooks_listing`. | One flag and one mapper case to add. |
| R9 | Codex types are **hand-written** for the subset, not generated. | The schema has 438 v2 files; a generator is more code to trust than 40 small structs, and tolerant decoding needs hand-written `init(from:)` anyway. | Upgrading Codex means reading a schema diff by hand (`scripts/codex-schema.sh` prints it). |
| R10 | **One Codex minor** is supported (`0.172.x`); Claude has a minimum (2.1.332) and no maximum. | app-server is marked experimental and churns; stream-json is the SDK's stable surface with versioned capabilities. | A Codex update disables Codex sessions until Octopod is updated. The UI says so and offers the terminal. |
| R11 | A request Octopod cannot decode is **pending and deny-only**, not auto-denied. | Fail safe without silently breaking the agent's turn; the user sees that something asked. | A stuck turn until the user denies or interrupts. |
| R12 | Session tables are **reset** by one migration (sessions, launch, pending decisions). | Decision 1: nothing needs migrating; two overlapping launch tables become one. | Test sessions vanish from the list once. Conversations themselves are untouched and resumable. |
| R13 | A user-typed passthrough command that changes the user's own configuration (`/config key=value`) **is sent**; Octopod never composes one itself. | It is the user's command, run by the CLI exactly as in their terminal. The palette marks such rows. | If the user disagrees, the row moves to "terminal" (one table entry). |
| R14 | Claude sign-in becomes `claude auth login` in a terminal window; **`submitLoginCode` and screen reading go**. | It removes the last place a screen is scraped and typed into. | The user pastes the code into a terminal instead of a text field. |
| R15 | `SessionInfo.needsTerminal` and `trustPrompt` leave the host's logic; "untrusted folder" is a new `SessionInfo.restriction`. | Both described TUI screens that no longer exist. | None on the wire: both were optional fields. |

## 12. Risks

1. **Protocol churn.** Both protocols move. Mitigation: tolerant decoders, the Codex version
   gate, a recorded-fixture suite per driver, opt-in live smoke before each release.
2. **`-p` and the subscription.** The session-view spec called headless `-p` a grey zone under
   Anthropic's terms for apps. The user has decided to use it (decision 2). The spike shows it
   runs on the subscription; policy can change. Exposure is one launcher (`ClaudeLaunch`).
3. **No broker.** A host crash ends every turn in flight. Accepted for v1 (decision 4); the
   interrupted state and Resume make it visible and recoverable.
4. **Codex trust.** §7.3: until P0 runs, untrusted folders are read-only. If Codex changes when
   it persists trust, the unit test still passes while the behaviour differs: P0 is re-run on
   every Codex upgrade (it is part of the upgrade checklist in the plan).
5. **Parity drift.** New CLI commands appear with every release. Claude's arrive through
   `initialize` and work as passthrough at once; Codex's need a table update.
6. **Claude runs without its trust dialog** in project folders. A hostile repository's
   `.claude/settings.json` hooks and MCP servers load in headless mode. Mitigation today: only
   user-added sources; a follow-up may add "first session in this project" confirmation.
7. **Unproven items [V]:** `apply_flag_settings {effortLevel}` (fallback: relaunch with
   `--effort`), fork at a message for Claude (fallback: terminal), `config/read` exposing
   project trust (fallback: file scan), Codex history completeness (fallback: R4).
8. **Output volume.** Partial messages and command output can be megabytes per minute. Bounded
   queues and 100 ms coalescing keep the host and the SSH link level; a session that outruns
   them is slowed by pipe back-pressure, not dropped.
9. **Large deletion.** About sixty source files and as many test files go while coverage must
   stay at 100%. The plan deletes only after integration is green, in three tasks that each
   end with the full check.

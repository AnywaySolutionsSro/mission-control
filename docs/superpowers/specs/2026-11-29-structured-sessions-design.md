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
4. **Sessions outlive the app** (this reverses the earlier "sessions die with the app"). A
   per-session broker keeps the agent running through an app quit, crash or update; the host
   re-attaches and replays (§6a). Only a reboot ends an agent, as it ends a terminal.
5. The live terminal pane becomes "Open in terminal" (§6.9). One driver per conversation, ever.
6. Approvals map onto the existing pending-decision, rules, phone, question and plan UI (§5).
7. Messages while working are injected (Claude) or steered (Codex). Model, effort and mode go
   through RPCs. Usage and limits come from protocol events.
8. The timeline is built from the live stream (§4.5).
9. Everything this makes dead is deleted (§10).
10. **Full CLI parity:** every user-facing function of the Claude Code TUI and the Codex TUI is
    reachable from Octopod, natively, by passthrough, or (only where the function is truly
    TUI-only) through "Open in terminal". §9 is the matrix.
11. **Feel:** the app is as effortless, fast and keyboard-driven as the terminal CLI, with smooth
    motion and deliberate focus management. §8a sets the budgets.

12. **A reliable replacement for terminal sessions, used from the MacBook.** Reliability is a
    goal of its own (§7a), and every budget is set for the MacBook-over-SSH path (§8a).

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
                                 │                │  BrokerTransport (unix socket)      │
                                 └────────────────┼─────────────────┼───────────────────┘
                                   octopod-agentd (one per session, outlives the app)
                                    journal on disk · SubprocessTransport
                                      claude -p … (own process group)   codex app-server (own group)
```

### 3.1 New code, by layer

| Layer | Where | What |
|---|---|---|
| Contracts | `Sources/MCHost/Drive/` | `AgentSession`, `AgentTransport`, `AgentEvent`, `ApprovalRequest`, `ApprovalAnswer`, `AgentCommand`, `AgentLaunchSpec`, `AgentFailure`, `AgentRuntime` |
| Transport | `Sources/MCHost/Drive/Transport/` | `SubprocessTransport` (`posix_spawn`, own process group), `BoundedLineReader`, `AgentEnvironment` |
| Broker | `Sources/MCHost/Broker/`, `Sources/octopod-agentd/` | `AgentBroker`, `Journal`, `BrokerServer`, `BrokerWire`; host side `BrokerTransport`, `BrokerLauncher`, `BrokerScanner` (§6a) |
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

`SubprocessTransport` is what the broker uses to run the agent (§6a); the host's drivers talk
to the broker through `BrokerTransport`, which has the same interface. `SubprocessTransport`:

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
- Every request Octopod sends has a timeout (30 s on a clock that does not count system
  sleep; none for the turn itself). A timeout fails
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
coalesces deltas (the first delta of an item is pushed at once, later ones at most every 50 ms; §8a) and closes running
items when a turn or the process ends. `watchTimeline` / `timeline(items, reset)` are unchanged
on the wire.

Item ids are a function of the stream alone (message ids, tool ids, a per-session counter for
notices), so a replay after a host restart rebuilds the same rows and a reconnecting client's
`after` still matches.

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
| Codex MCP tool, in any mode including `bypass` | always pending, never rule-allowed: Codex marks every MCP tool call as the user's alone to allow, and no mode answers for the user (amended in I2's review; the earlier `bypass-mode` allow is gone) |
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
| 6.2 | **Quitting the app** | The host detaches. Every broker and agent keeps running (§6a). |
| 6.3 | **Relaunch** | Scan, re-attach, replay and restore (§6a.2). A session is shown in the state it is really in. Only a session whose agent is gone (reboot, broker death) shows `interrupted`, with a notice; its pending decisions expire; it resumes on the first input or, with `ResilienceConfig.autoResume`, at start. |
| 6.4 | **Interrupt** | `interrupt()`. The turn ends `interrupted`; open approvals are cancelled; running items close. Claude answers `still_queued`; unsent messages show `dropped`. |
| 6.5 | **End** | `retire`: `stop()`, expire decisions, remove the session (worktree, attachments, timeline) as today. |
| 6.6 | **Agent crash** | `exited` with `crashed`: status `errored`, notice with the stderr tail's last line (sanitized), pending decisions expired. "Resume" starts a new process on the same conversation. Three crashes within a minute stop automatic resuming. |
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

## 6a. Durable sessions: the broker

User requirement (binding): Octopod must be a suitable, functional and reliable replacement
for direct terminal sessions, reachable from the MacBook. A TUI in tmux survives the app. So
must a structured session: **quitting the app, a crash or a Sparkle update never ends a session,
a turn or an open approval.**

### 6a.1 `octopod-agentd`

One small process per session, with no UI. Its code lives in `Sources/MCHost/Broker/` (so the
100% gate covers it); the executable target `octopod-agentd` is a few lines of `main` (R20).

- **Lifetime.** The host runs the installed copy (`<data>/bin/octopod-agentd-<build>`) in
  launcher mode: it re-spawns itself with `POSIX_SPAWN_SETSID` (its own session and process
  group, no controlling terminal, stdio on `/dev/null`) and exits, so the broker is a child of
  launchd, not of the app. Nothing the app's exit does reaches it. A broker keeps running the
  build that started it; an update installs a new copy beside it and old copies are removed
  when no broker's `meta.json` names them.
- **Agent.** The broker starts the agent with `SubprocessTransport` (§3.3): it owns the agent's
  stdio and its process group.
- **Journal.** Every line from the agent (`in`) and every line written to it (`out`) is
  appended, with a sequence number that only grows, to `<data>/agents/<sessionId>/` (directory
  0700, files 0600): 4 MiB segments of JSON Lines, `{seq, dir, at, id?, line}`.
  **Journal before deliver:** a record is appended before it is sent to the host (`in`) or
  written to the agent (`out`). The reader tolerates a torn last line.
- **Socket.** `<data>/agents/<first 12 hex of the session id>.sock`, mode 0600 in the 0700
  data folder; the path length is checked against `sun_path` before spawning. Peers are checked
  with `PeerCredentials` (same uid, or the connection is closed). **One host at a time:** a
  second connection is refused with `busy` unless the first peer's process is gone.
- **No host attached.** The agent keeps running. Its output is journaled. An approval request
  simply waits, as a prompt in a terminal would, until a host attaches and the user answers.
- **Power.** While no host is attached and the agent produced output in the last two minutes,
  the broker holds the same power assertion `KeepAwake` uses (when the user has it on), so a
  running turn does not let the Studio idle-sleep after the app quit.
- **Exit.** When the agent exits, the broker journals the exit, writes `final` into
  `meta.json`, tells an attached host, removes its socket and exits. The folder stays for the
  host to collect and delete. `SIGTERM` makes it stop the agent gracefully first.
- **Never:** a network socket, a shell string, or trust in what it reads. Socket lines are
  bounded (8 MiB + envelope) and strictly decoded; an invalid line closes that connection.

### 6a.2 The host's side

`BrokerTransport` conforms to `AgentTransport`, so the drivers' protocol code is unchanged. It
also conforms to `ReplayingTransport` (a new protocol beside it):

```swift
public protocol ReplayingTransport: AgentTransport {
    /// Non-nil when this transport attached to an agent that was already running: every retained
    /// record, oldest first. The live stream then continues after the last one.
    func replay() async -> TransportReplay?
}
public struct TransportReplay: Sendable, Equatable { public let records: [JournalRecord]; public let gaps: [ClosedRange<Int64>] }
public struct JournalRecord: Sendable, Equatable, Codable {
    public enum Direction: String, Sendable, Codable { case agentToHost = "in", hostToAgent = "out" }
    public let seq: Int64; public let direction: Direction; public let at: Date; public let id: UUID?; public let line: Data
}
```

Wire between host and broker (JSON Lines, protocol version 1):

| Host → broker | Broker → host |
|---|---|
| `hello {protocols: [1], build, afterSeq}` | `welcome {protocol, build, sessionId, agent: ProcessIdentity, firstSeq, lastSeq, state}` or `busy` / `unsupported` |
| `write {id, line}` (the id makes a retry harmless) | `written {id, seq}` or `refused {id, reason}` |
| `checkpoint {seq}` (nothing at or before `seq` is needed to restore) | `record {seq, dir, at, id?, line}` |
| `pin {seq}` (keep the handshake) | `gap {from, to}` (records dropped by compaction) |
| `closeInput`, `stop {graceMs}`, `ping` | `degraded {reason}` / `recovered`, `exited {exit, seq}`, `pong` |

**Restore.** A driver whose transport has a replay does not handshake. It folds the records in
order: an `out` record is "this was already sent" (its request id is registered, an approval
answer closes that approval); an `in` record goes through the normal mapper with the record's
own time. The result is the driver's exact state: conversation, catalog, running turn, open
approvals, streamed items. Events produced while restoring are marked by the engine as replay:
they rebuild the timeline and re-bind approvals to their stored `DecisionRecord`s (matched by
request id), but they send no push, no notification and no second answer. A stored decision
that was resolved but whose answer never reached the agent is sent once after the restore.

**Exactly once.** Every write carries an id (the message's `clientId`, or one derived from the
decision id). The broker journals the id and ignores a repeat. So a host that crashed between
"decided" and "written", or a laptop that resends after a reconnect, never doubles an answer or
a message.

**Compaction.** Bounded and host-driven, because the broker treats lines as opaque:

- The host sends `pin` after `ready` (the handshake is never dropped) and `checkpoint` when a
  turn has ended with no approval open. The broker deletes whole segments at or before the
  checkpoint, except the pinned ones. Older conversation is recoverable from history (§4.5).
- The host gives the broker a short list of **ephemeral prefixes** at spawn (Claude
  `{"type":"stream_event"`; Codex the delta notifications). Matching records are redundant with
  the complete message that follows. They live in their own 8 MiB ring and are the first thing
  dropped; a `gap` tells the reader.
- Cap: 64 MiB of essential records per session. At the cap, or when an append fails (disk
  full), the broker **stops reading the agent** (the pipe pushes back; nothing is lost), reports
  `degraded`, and retries. It never delivers what it could not journal.

**Start-up** (`HostEngine.start`, replacing the old recover step):

1. Scan `<data>/agents/*/meta.json` (bounded, strictly decoded, the session id must match the
   folder and be a UUID).
2. **Live broker:** connect, check the peer, `hello`. Attach, replay, restore. The session
   continues in the state it is really in: working, waiting on an approval, or idle.
3. **Incompatible broker** (`unsupported`): drain it. `SIGTERM` by verified identity, wait for
   its `final` journal, then treat as dead. The session resumes under a new broker; a turn that
   was running shows as interrupted.
4. **Dead broker, folder present:** read the journal from disk through the same restore path
   to learn how it ended, add the notice, delete the folder. If the agent's process group is
   still alive (the broker was killed), reap it by verified identity (R7).
5. **Broker without a session in the store:** `stop` it and delete its folder.
6. **Session without a broker:** cold. Its agent starts, with `--resume` / `thread/resume`, on
   the first input (R6).

**Quit** detaches: the host closes its sockets and leaves every broker running. Only "End
session", a terminal hand-off, the drain in step 3 and a reboot stop an agent.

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
- **The broker is not a privilege boundary and not a network service.** It runs as the user,
  listens only on a 0600 unix socket in the 0700 data folder, accepts only same-uid peers and
  one host, and holds the journal at 0600. The journal contains what a terminal scrollback
  would (tool input and output, possibly secrets the agent printed): it is deleted with the
  session, capped in size, never logged and never sent anywhere but the attached host. What the
  host reads back from a journal or a broker is as untrusted as the agent's own output.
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

## 7a. Reliability

Reliability is a goal of its own. Each row has an owner task with tests, and the acceptance
script (`scripts/terminal-parity.sh`) runs the user-visible ones end to end.

| # | What happens | What the user gets | How | Task |
|---|---|---|---|---|
| 1 | The app quits, crashes or is updated mid-turn | the turn runs on; on return the conversation shows everything, in order, once | broker, journal, re-attach and restore (§6a) | B1–B3, C5, X5, I6 |
| 2 | The same, with an approval open | the same card, still pending; answering works exactly once | request re-bound to its stored decision; write ids | I6 |
| 3 | The MacBook's link drops, the lid closes, Wi-Fi changes | a quiet "Reconnecting…" chip after 1 s; typing keeps working; on return no row is missing or doubled | snapshot + `watchTimeline(after:)`; sends held with their `clientId` and flushed in order; host ignores a repeated `clientId` | N1 |
| 4 | A slow or lossy link (150 ms RTT, 1% loss) | the composer and focus never wait; streaming stays readable | per-client squashing and adaptive coalescing, appended deltas, SSH compression, bounded outbox (§8a.7) | N2 |
| 5 | The Studio sleeps and wakes | sessions continue; no spurious timeouts or errors | `KeepAwake` while a turn runs (host or broker); request timeouts on a clock that does not count sleep; the client reconnects | N3, B2 |
| 6 | The agent crashes | the session says so, keeps its conversation, and "Resume" continues it | `exited(crashed)` → `errored`, journal collected, resume under a new broker | N3 |
| 7 | The agent is logged out | "Login required" on every session of that agent; after signing in, the session continues without a restart where the CLI allows | `notice(.authRequired)` (§6.7) | N3 |
| 8 | The subscription limit is hit | a banner with the reset time; nothing retries by itself; the next message works after the reset | `limits` (§6.10) | N3 |
| 9 | The disk fills while journaling | sessions pause instead of losing data; a banner and a push say why; they continue when space returns | journal before deliver; back-pressure; `degraded` / `recovered` | B1, B2, N3 |
| 10 | A session runs for hours with thousands of rows | no slowdown, no growth without bound | caps on the journal, timeline stores and queues; soak test with thresholds | N4 |
| 11 | The broker itself dies | the session shows interrupted, with everything up to that point; Resume continues | journal read from disk; agent group reaped | I6 |
| 12 | The Studio reboots | as a terminal: agents are gone; sessions show interrupted and resume | start-up step 6 | I6 |

**Zero data loss** means: every line the agent wrote before it exited is either in the
conversation the user sees or covered by a `gap` whose content the complete message that
followed contains; every message the user sent and every decision the user made reaches the
agent exactly once or is visibly marked as not delivered.

## 8. UI changes

Builds on the layered-glass session view; nothing about the look changes.

- **Header:** the Conversation / Terminal toggle goes. "Open in terminal" (⌘T) moves into the
  session's More menu and asks before it interrupts. Chips: agent, model, mode, context %, and
  when relevant "MCP needs sign-in", "Untrusted folder", "Login required".
- **Conversation:** assistant text streams. Tool capsules nest subagent work, show "edited",
  and close as "interrupted" when a turn dies. Notices are thin centred rows.
- **Feel:** every surface below meets the budgets, keys, focus rules and motion rules of §8a.
- **Composer:** Return sends whether or not the agent is working. A message sent mid-turn shows
  a small "delivered into the current step" state from `inputState`, or "dropped" after an
  interrupt (with "Send again"). `QueuedMessages`, the queued bubble and "Send now" go.
  Shift-Tab cycles the mode. The model and effort menus list what the catalog reports and apply
  at once (no restart, except Claude bypass, R3).
- **Command palette** (⌘K) and inline completion (`/`): fed by `sessionCatalog`. Sections: Octopod actions (native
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

## 8a. Feel

User requirement (binding): working in Octopod must be as effortless as the terminal CLI: swift,
intuitive, comfortable, with smooth animation and deliberate focus management. This section
turns that into budgets that tests and the final walk check. Where the session-view spec says
"Escape cancels, never interrupts" and gives `a`/`d` for approvals, this section replaces it
(R17, R18).

### 8a.1 Latency

Three columns. **Local**: on the Mac showing the window; the host is not involved, so the
number is the same at the Studio and on the MacBook. **Studio**: the Studio's own window.
**MacBook**: over the existing path (`SSHChannel` → `mc-relay` → control socket), as median on a
good link (RTT ≤ 30 ms) and as 95th percentile on a degraded one (150 ms RTT, 1% loss). The
MacBook is the main seat: no interaction may feel slower there than the link itself.

| Interaction | Local | Studio | MacBook, good link (median) | MacBook, degraded (p95) |
|---|---|---|---|---|
| Keypress to glyph in the composer; nothing is sent, only the composer is invalidated | ≤ 16 ms (≤ 8 ms at 120 Hz) | — | same as local | same as local |
| Return to the user's bubble (optimistic echo keyed by `clientId`; the host's item replaces it in place; "sending…" after 2 s unconfirmed) | ≤ 16 ms | — | same as local | same as local |
| Host confirms the sent message | — | ≤ 50 ms | ≤ 80 ms | ≤ 600 ms |
| First streamed token on screen after the host reads it | — | ≤ 50 ms | ≤ 65 ms | ≤ 450 ms |
| Streaming cadence once started | — | every frame | ≥ 20 updates/s | ≥ 4 updates/s, each complete to that moment; never a growing backlog |
| Session switch, seen before (warm): conversation at its scroll position, composer focused with draft and caret | ≤ 100 ms | — | same as local | same as local |
| Session switch, first open (cold): skeleton and a focused, typing composer at once; then the conversation | skeleton ≤ 50 ms | ≤ 300 ms | ≤ 350 ms | ≤ 1 s |
| Palette (⌘K) or inline completion open; keys typed during the animation are kept | ≤ 50 ms | — | same as local | same as local |
| Completion filtering per keystroke over 500 commands | ≤ 8 ms | — | same as local | same as local |
| `@` file results after the last keystroke (60 ms debounce included); agents and skills are local | — | ≤ 150 ms | ≤ 180 ms | ≤ 700 ms |
| Approval card on screen after the host reads the request | — | ≤ 100 ms | ≤ 115 ms | ≤ 500 ms |
| Approving with one key: the card resolves at once; the host writes the answer ≤ 20 ms after it receives `decide` | ≤ 16 ms | ≤ 20 ms | ≤ 50 ms | ≤ 600 ms |
| Interrupt: "Stopping…" at once; the host sends the interrupt ≤ 20 ms after receiving it | ≤ 16 ms | ≤ 20 ms | ≤ 50 ms | ≤ 600 ms |
| Reconnect after a drop: chip after 1 s; on return the conversation is current | — | — | ≤ 1 s after the link is back | ≤ 3 s after the link is back |

### 8a.2 Throughput and memory

- **60 fps while streaming.** With 2 000 characters per second arriving in a conversation at
  its 5 000-item cap, no frame takes longer than 16.7 ms on average and none longer than 33 ms.
- **How.** Rows are lazy and windowed (the existing 200-row window). One delta invalidates
  exactly one row. Only the open tail block of a streaming message is parsed again; finished
  blocks come from `MarkdownCache`. Row heights of finished rows are never measured again. The
  host coalesces deltas: the first delta of an item goes out at once, later ones at most every
  50 ms (§4.5); the client applies at most one update per frame.
- **Main-thread cost per applied update:** ≤ 4 ms median, ≤ 8 ms worst, at the cap.
- **Memory:** ≤ 40 MB in the client per session at the cap; ≤ 32 MB in the host per session's
  timeline; sessions not opened for 10 minutes keep only their last window in the client.

### 8a.3 Keyboard

Everything is reachable without the mouse, with the TUIs' own keys where they have one.

| Key | Does | TUI equivalent |
|---|---|---|
| Return / ⇧Return | send / newline. Sends whether or not the agent is working. | same |
| Esc | closes the topmost transient thing (completion, palette, sheet, panel); with none open and a turn running, **interrupts**; otherwise nothing | Esc |
| Esc Esc (within 500 ms, idle, empty composer) | opens Rewind at the last user message; ↑/↓ pick, Return confirms | Esc Esc |
| ⇧⇥ | next permission mode | ⇧⇥ |
| ↑ / ↓ (caret on the first / last line) | previous / next prompt of this session's history; the unsent draft is kept at the bottom | ↑ / ↓ |
| `/` at the start | inline slash completion | `/` |
| `@` at a word start | inline file, agent and skill mentions | `@` |
| Tab or → (caret at the end) | accept the highlighted completion | Tab |
| ⌘K | global palette (commands, sessions, projects) | — |
| ⌃⇥ / ⌃⇧⇥, ⌥⌘1…9 | next / previous session in sidebar order; the nth session | tmux window keys |
| ⌘1…3 | areas, as today | — |
| y / n / a (approval card focused) | allow / deny (focuses the note field; Return sends) / allow for this session (only when offered; otherwise the key does nothing) | 1 / 3 / 2 |
| ⌘↩ (anywhere in the session) | jump to this session's oldest pending approval | — |
| ⌘. | interrupt, from anywhere | Esc |
| ⌘T | open in terminal / return to Octopod | — |
| ⌘N | new session in the current project | `claude` in a shell |
| `?` (list focused) or ⌘/ | shortcut overlay: every shortcut that works right now, from one table | `?` |

Every key hint shown in the UI (on cards, buttons, the overlay) is drawn from the same
`ShortcutCatalog` the key router uses, so a hint cannot name a key that does nothing.

### 8a.4 Focus

One `FocusCoordinator` owns where focus is; views bind to it and never move focus themselves.

1. Focus is always on one of: a session's composer, its conversation list, an approval card, a
   transient (completion, palette, sheet, panel), the sidebar, or the terminal pane.
2. Opening a transient remembers the target it took focus from. Closing it, by any route,
   returns focus there. If that target no longer exists, focus goes to the session's composer.
3. Switching sessions focuses the new session's composer and restores its draft, caret and
   selection, and the conversation's scroll position.
4. **An approval never steals focus from typing.** If the composer changed within the last
   1.5 s or has unsent text, the card appears with a hint ("⌘↩ to review") and focus stays.
   Otherwise the card takes focus. A focused card that resolves returns focus per rule 2.
5. Typing a printable character while the conversation list has focus moves focus to the
   composer and keeps the character.
6. In terminal state the terminal pane has focus; ⌘T is the way out.
7. VoiceOver follows the same order: header, banners, conversation (oldest to newest), pending
   approval, composer. A new approval is announced politely, not assertively, while typing.

### 8a.5 Motion

- Springs from `Theme/Motion.swift`, 0.16–0.3 s, all interruptible: a new target redirects the
  running animation, and input is accepted from the first frame.
- Animated: a bubble or card arriving or resolving, the palette and completion list, session
  switches (a cross-fade ≤ 0.16 s; no slide), banners.
- **Never animated:** streamed text; anything that would move the line the user is reading or
  the caret. Content arriving above the viewport adjusts the scroll offset without motion.
- **Follow-tail:** the view follows new output only while the user is within 40 pt of the
  bottom. Scrolling up stops following at once and shows a "Jump to latest" pill (End or ⌘↓).
  Nothing ever scrolls a reading user back down.
- **Reduce Motion:** springs become ≤ 0.1 s opacity fades or nothing; no scale or offset.

### 8a.6 Efficiency

Steps beyond the text itself, counted in key chords. The target is the TUI's count or fewer; a
test per loop fixes the number.

| Loop | Octopod | TUI |
|---|---|---|
| Reply in the open session | 1 (Return) | 1 |
| Reply while the agent works | 1 | 1 |
| Approve | 1 (y) | 1 |
| Approve for the session | 1 (a) | 2 |
| Deny with a note | 2 (n, Return) | 2 |
| Answer a one-question prompt | 2 (digit, Return) | 2 |
| Interrupt | 1 | 1 |
| Cycle the mode | 1 | 1 |
| Run a slash command by prefix | 3 (`/`, Tab, Return) | 3 |
| Mention a file by prefix | 2 (`@`, Tab) | 2 |
| Recall the last prompt and resend | 2 (↑, Return) | 2 |
| Switch to the next session | 1 (⌃⇥) | 2 (tmux prefix, key) |
| Jump to the session that needs me, and approve | 2 (⌘↩ from the inbox or ⌃⇥, y) | 3+ |
| Start a session in the current project | 2 (⌘N, Return after the prompt) | 2+ (`claude`, Return, Return after the prompt) |
| Open in a terminal (idle) / return | 1 / 1 (⌘T) | — |
| Rewind to the previous user message | 3 (Esc, Esc, Return) | 3 |

### 8a.7 Remote first

What keeps the MacBook responsive on any link:

- **Nothing local waits for the host.** Typing, echo, focus, switching to a cached session,
  the palette, drafts and history are local. The link only delays confirmation.
- **Appended deltas.** A growing message travels as `timelineAppend(itemId, offset, text)`,
  not as the whole text again; the complete item is sent when it finishes. A client that
  misses an append (an offset that does not match) asks for the item again.
- **Squashing.** In each client's outbox a newer update to an item replaces an older one that
  has not left yet. A slow link gets fewer, larger updates, never a queue of stale ones.
- **Adaptive coalescing.** The host widens a client's delta interval from 50 ms up to 250 ms
  while that client's outbox is behind, and narrows it again when it drains.
- **Compression.** The control channel's SSH runs with compression on the MacBook path; the
  JSON stream shrinks several times. Artifact and port-forward channels are left as they are.
- **Back-pressure, bounded.** A client that stays behind past the existing buffer limit is
  dropped and resynced from a snapshot (as today), never allowed to grow the host's memory.
- **Approvals and inputs jump the queue.** Decisions, questions and input states are never
  squashed and are sent before pending timeline updates.

## 9. Parity matrix

Status: **native** (Octopod UI over a protocol call), **passthrough** (the text is sent to the
agent, which runs it; the result arrives in the stream), **terminal** ("Open in terminal", with
the reason it cannot be otherwise), **n/a** (it only changes how the TUI itself draws or is
removed in the supported version; nothing to offer).

Sources: `claude --help`, the recorded `initialize` reply (259 commands and skills, 2.1.332),
`sdk.d.ts` control requests, `codex --help`, the generated app-server schema (189 client
methods, 10 server requests, 87 notifications, 0.172.0). Codex's TUI does not publish its
built-in slash list through app-server; the Codex rows come from the TUI's known set. Task X4
checked them against the strings of the 0.172.0 binary and added the rows from `/plan` down,
and the note on `/title`. `CodexParity` holds the table as data.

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
| `/rename` | `thread/name/set` | title field | native |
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
| `/theme`, `/statusline`, `/title`, `/keymap`, `/vim`, `/raw`, `/realtime`, `/voice`, `/pet` | — | — | n/a: TUI drawing, key handling and voice (in 0.172 `/title` chooses what the terminal title shows; it does not rename the thread) |
| `/plan` | `collaborationMode` per turn | mode chip | native |
| `/export` | the host renders the timeline to Markdown | More › Export (an artifact) | native |
| `/pwd` | the session's folder | Session info | native |
| `/recap` | — | → terminal | terminal: the recap is written by the TUI itself |
| `/settings`, `/import`, `/prompts`, `/setup-default-sandbox`, `/daybreak` | — | → terminal | terminal: they write the global Codex configuration or an account setting |
| `/archive`, `/delete` | — | → terminal | terminal: they change Codex's own list of saved conversations |
| `/worktree`, `/cd` | — | → terminal | terminal: a session's folder is fixed; a worktree is a new Octopod session |
| `/app`, `/ide`, `/daemon`, `/rc`, `/subagents`, `/warnings`, `/rollout` | — | → terminal | terminal: screens and services of the TUI and of Codex's own background server |
| `/test-approval`, `/debug-m-drop`, `/debug-m-update` | — | — | n/a: Codex's own debugging |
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
and `TranscriptTailer` (Claude history); `ConversationIndex` (the Resume list); `OrphanReaper` (agents of dead brokers); `ReadinessProbe`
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
| R6 | A session whose agent is **alive is re-attached at start**; only a session whose agent is gone is cold, and its process is spawned **lazily** (first input or Resume). | Re-attach costs nothing and keeps turns and approvals. Starting twenty agents after a reboot would cost memory and subscription context for sessions the user may not touch. | First message after a reboot waits a second or two for the handshake. |
| R7 | An agent is killed by the host at start only when **its broker is dead and its process group still lives**, or its broker has no session; always by pid + pgid + start time + executable from `meta.json`. | A live broker is the owner and is re-attached, never killed. A leaderless agent would finish its turn with nobody to answer, and could collide with a resume. | A matching-identity mistake would kill an unrelated process; four fields must agree to make that negligible. |
| R8 | `--include-hook-events` is **not** passed. | Hook output is large, untrusted and not something the UI shows; `/hooks` is served by `get_hooks_listing`. | One flag and one mapper case to add. |
| R9 | Codex types are **hand-written** for the subset, not generated. | The schema has 438 v2 files; a generator is more code to trust than 40 small structs, and tolerant decoding needs hand-written `init(from:)` anyway. | Upgrading Codex means reading a schema diff by hand (`scripts/codex-schema.sh` prints it). |
| R10 | **One Codex minor** is supported (`0.172.x`); Claude has a minimum (2.1.332) and no maximum. | app-server is marked experimental and churns; stream-json is the SDK's stable surface with versioned capabilities. | A Codex update disables Codex sessions until Octopod is updated. The UI says so and offers the terminal. |
| R11 | A request Octopod cannot decode is **pending and deny-only**, not auto-denied. | Fail safe without silently breaking the agent's turn; the user sees that something asked. | A stuck turn until the user denies or interrupts. |
| R12 | Session tables are **reset** by one migration (sessions, launch, pending decisions). | Decision 1: nothing needs migrating; two overlapping launch tables become one. | Test sessions vanish from the list once. Conversations themselves are untouched and resumable. |
| R13 | A user-typed passthrough command that changes the user's own configuration (`/config key=value`) **is sent**; Octopod never composes one itself. | It is the user's command, run by the CLI exactly as in their terminal. The palette marks such rows. | If the user disagrees, the row moves to "terminal" (one table entry). |
| R14 | Claude sign-in becomes `claude auth login` in a terminal window; **`submitLoginCode` and screen reading go**. | It removes the last place a screen is scraped and typed into. | The user pastes the code into a terminal instead of a text field. |
| R15 | `SessionInfo.needsTerminal` and `trustPrompt` leave the host's logic; "untrusted folder" is a new `SessionInfo.restriction`. | Both described TUI screens that no longer exist. | None on the wire: both were optional fields. |
| R16 | Sessions switch with **⌃⇥ / ⌃⇧⇥ and ⌥⌘1…9**; ⌘1…3 stay the areas. | ⌘1…3 already switch areas and are learned; the session keys must not collide. | One table in `ShortcutCatalog` to change. |
| R17 | Approval keys become **y / n / a** on a focused card. The old list keys `a` (approve) and `d` go. `a` means "for this session" and does nothing when that is not offered. | TUI parity, and `a` must never silently fall back to a plain allow under its new meaning. | Users of the old `a` press it and nothing happens once; the hint on the card shows `y`. |
| R18 | **Esc interrupts** when nothing transient is open and a turn runs. | TUI parity (binding). The earlier rule protected against an accidental interrupt; the order "close transients first" keeps most of that. | An interrupt by a stray Esc: the turn stops, the conversation is intact, and ↑ Return resends. |
| R19 | Budgets are enforced by **deterministic counts** in the gate (rows invalidated, blocks parsed, messages sent, chords per loop) and by **wall-clock** limits with 5× headroom; the real limits run with `OCTOPOD_PERF_STRICT=1` in a release build during the final walk. | Wall-clock thresholds flake under coverage instrumentation and parallel tests; counts do not. | A real slowdown smaller than 5× passes the gate and is caught only at the walk. |
| R20 | The broker's code lives **in the `MCHost` target**; `octopod-agentd` is a thin executable over it. | The transport, socket and journal code are shared with the host and covered by the same gate; no contract type has to move. | The daemon binary carries code it does not use (a few MB). Splitting a target later is mechanical. |
| R21 | **Journal before deliver**, no `fsync`. | Exactly-once and gap-free replay need the journal to lead. A power loss ends the agents anyway, so syncing buys nothing. | A kernel panic can lose the tail of a journal of an agent that is also gone. |
| R22 | Drivers **restore by folding the journal** (`ReplayingTransport`), not by snapshotting their state. | One code path (the mapper) defines state; a snapshot format would be a second protocol to keep compatible across app updates. | Restore time grows with the retained journal: bounded by the checkpoint at every turn end (a long single turn replays a few MiB). |
| R23 | Compaction is **driven by the host** (`pin`, `checkpoint`, ephemeral prefixes); the broker never parses agent lines. | An old broker must keep working with a newer host and a newer CLI; it can only do that if it knows nothing about the protocol it carries. | With no host attached for a very long turn, the journal reaches its cap and the agent is paused until a host attaches. |
| R24 | The host supports broker wire **protocol 1 for as long as brokers of it can exist**; anything else is drained by `SIGTERM` and resumed. | An update must not strand running sessions. | A drained session loses its in-flight turn (shown as interrupted), once, on such an update. |
| R25 | Streaming text crosses the wire as **appended deltas** (`ServerMessage.timelineAppend`), added by task N2. | Re-sending a growing message is quadratic: megabytes for one long answer, which a degraded link cannot carry. | One more message kind and an offset check in the client. |
| R26 | While disconnected the **composer stays enabled** and holds sends (the existing offline queue); the earlier "disconnected: composer disabled" state goes. | A terminal over SSH lets you keep typing; a blocked field is the opposite of effortless. | A held message is sent late; it is visibly "waiting for the Studio" and can be cancelled. |

## 12. Risks

1. **Protocol churn.** Both protocols move. Mitigation: tolerant decoders, the Codex version
   gate, a recorded-fixture suite per driver, opt-in live smoke before each release.
2. **`-p` and the subscription.** The session-view spec called headless `-p` a grey zone under
   Anthropic's terms for apps. The user has decided to use it (decision 2). The spike shows it
   runs on the subscription; policy can change. Exposure is one launcher (`ClaudeLaunch`).
3. **The broker is new, long-lived code.** A bug in it can strand or stall a session, and it
   outlives app updates. Mitigation: it is small and protocol-agnostic (R23), fully covered,
   soaked (N4), and every failure of it degrades to "interrupted, Resume" (§7a row 11).
   **Detached survival is unproven [V]:** P0 checks that the broker outlives a quit, a
   `kill -9`, a replaced app bundle and the relaunch LaunchAgent's job teardown. Fallback: start
   it through `launchctl bootstrap gui/<uid>` with a transient plist in the data folder.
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
   queues and 50 ms coalescing keep the host and the SSH link level; a session that outruns
   them is slowed by pipe back-pressure, not dropped.
9. **Large deletion.** About sixty source files and as many test files go while coverage must
   stay at 100%. The plan deletes only after integration is green, in three tasks that each
   end with the full check.
10. **Feel regressions are easy to add.** One synchronous call on the main actor breaks a
   budget. Mitigation: signposts on every budgeted interval, the counting tests of R19, and
   the strict run in the final walk.
11. **Idle agents hold memory.** Every open session keeps its agent process, as a TUI in tmux
    did. Twenty sessions are twenty processes. A follow-up may park long-idle agents.
12. **The journal holds sensitive text on disk** (§7.1). It is private to the user, capped and
    deleted with the session, but it exists where the old engine kept nothing but tmux memory.

## 13. Amendments from the P0 probes (2026-11-29)

Source: `docs/research/2026-11-29-structured-sessions/probes.md`. These override the sections they name.

- **R2 confirmed.** `--permission-mode default` is accepted (`manual` is an alias).
- **R3 changed.** `--allow-dangerously-skip-permissions` is **never** passed. A bypass session launches with `--permission-mode bypassPermissions` alone (probed: it starts in bypass without the flag). Switching a running session into bypass is refused by the CLI (`bypass_not_launched`), so it restarts with `--resume` and `--permission-mode bypassPermissions`. A test asserts that no launch line ever contains the allow flag.
- **R4/R6 changed (Codex history).** `thread/turns/list` returns an empty page for a thread that isn't loaded. History is read only after `thread/resume`, which loads it completely (6/6 turns, 23/23 items probed).
- **§7.3 changed.** Case (d) is dropped: a `config` override does not stop the trust write. Case (c), a read-only start and then `thread/settings/update` to workspaceWrite, wrote nothing at start, but the turn level is unproven, so untrusted folders stay read-only + on-request with the banner. `CodexTrust.level` uses `config/read` (it exposes `projects[<path>].trust_level`), and the file scan is the fallback only.
- **Effort confirmed.** `apply_flag_settings {settings:{effortLevel}}` works (checked with `get_settings`). No relaunch fallback is needed.
- **Fork at a message.** `--resume-session-at <id> --fork-session` is accepted, and an unknown id is rejected. Whether it truncates is unproven without a turn, so the live smoke in Z1 must prove it before the parity row is marked native. Until then it is "terminal".
- **R14 refined.** Claude sign-in runs `claude auth login` (subscription). Octopod never offers `--console`, which is API billing.
- **Hooks (owner ruling, 2026-11-29).** The owner's Codex hooks now return valid output (a Codex-only adapter in `~/.codex/hooks/`). For parity with the terminal, Octopod Codex sessions **run the user's hooks by default**: no `--disable hooks` and no `features.hooks=false`. A launch option `hooksEnabled` (default true) turns them off. `hook/started` and `hook/completed` map to quiet notices and never to conversation text. This overrides §4.3 and the plan's "hooks disabled" wording.
- **`CLAUDE_CONFIG_DIR` is kept** in the child environment (parity). Every other `CLAUDE*`/`ANTHROPIC*` variable is stripped.

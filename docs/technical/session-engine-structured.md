# Session engine: structured sessions

> **Being built.** Only the driver contracts, the wire types, the live timeline and the session reducer are in `Sources/`. Nothing drives a session through them yet. This page describes each part as its code lands.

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
- **Fed sessions.** Either call marks the session fed. Its tailer is dropped, a later watch
  reads no transcript, and `move` refuses it. The transcript tail loop stays for the tmux
  engine until that engine is removed.
- **Pacing.** Apart from the answer to its watch, a watcher gets at most one message per
  `pushInterval` (50 ms) and session:
  - `ingest` pushes at once only to a watcher that got nothing within `pushInterval`;
  - the others get their items on the tick (`interval`, 100 ms);
  - a tick within `pushInterval` of an `ingest` push skips that watcher.

  `SessionTimeline` and `Watcher` (`Sources/MCHost/Timeline/SessionTimeline.swift`) hold
  each session's store, flag and watchers, and each watcher's pacing.

  A burst never fills a slow client's outbox. Past `maxItems` pending ids, the watcher is reset
  instead.
- **Bounds.** The usual bounds apply: at most `maxItems` (5 000) items per session, and unknown
  or oversized items are dropped. `maxMessageBytes` is 768 KiB, so a message at
  `maxTextBytes` fits even when each character encodes as two bytes.

### Tests

- `Tests/MCHostTests/Drive/LiveTimelineTests.swift` covers coalescing, sanitizing, every bound,
  the cost of many small deltas, eviction and closing.
- `Tests/MCHostTests/Drive/SessionReducerTests.swift` covers every row of the table.
- `Tests/MCHostTests/TimelineServicePushTests.swift` covers the push API and pacing, with a
  manual clock: a 10 000-item burst against a slow client, and fed versus tailed sessions.

## Updating this page

Each change that lands a part of the new engine documents that part here, in the same commit. Describe only what the code does. The design stays in the spec.

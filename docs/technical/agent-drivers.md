# Agent drivers: contracts

> This area is being rebuilt. The tmux engine is replaced by structured drivers; see
> `docs/superpowers/specs/2026-11-29-structured-sessions-design.md`. Today the code holds the
> contracts only. No transport or driver implements them yet, and `HostEngine` does not use them.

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

## Transport

`AgentTransport` is one agent process with line-delimited stdin and stdout.

- `start()` spawns the process and returns the stream of `TransportEvent`s: `line(Data)`,
  `oversizedLine(bytes:)` and `exited(AgentExit)`. `exited` is the last event.
- `write(_:)` writes one line. `closeInput()` closes stdin. `stop(grace:)` ends the process
  and returns its `AgentExit`.
- `identity()` returns the `ProcessIdentity` (pid, process group and start time).
- `TransportSpec` names an executable, an argument array, the whole environment and the
  working directory.

## Session

`AgentSession` is one session's agent. Its `events` stream carries `AgentEvent`s in order and
ends with `exited`. Its methods throw `AgentFailure`: `start`, `send`, `cancelInput`,
`interrupt`, `answer`, `apply`, `perform`, `searchFiles` and `history`. `stop()` returns the
`AgentExit`.

`ApprovalRequest` is what an agent asks before it goes on: a tool call, a question, a plan or
an elicitation. `ApprovalAnswer` is the reply. Their strings and JSON values come from the
agent and are untrusted.

## Live timeline and session reducer

Two pure values in `Sources/MCHost/Drive/` turn a driver's `AgentEvent`s into what the UI
renders. Nothing calls them yet; the engine's event pump (a later task) will.

**`LiveTimeline`** (`LiveTimeline.swift`), one per session, turns `item` and `textDelta`
events into `TimelineItem`s to store. The caller passes the clock in.

- The first delta of an item is returned at once. Later deltas grow the item and are returned
  at most every `flushInterval` (50 ms, spec §8a.2): from `apply` when one is due, else from
  `flush(at:)`, which the caller runs on a timer.
- Streamed text is kept raw, at most `maxRawBytes` (1 MiB) per item; past that further deltas
  are dropped and the text ends with `…`. The whole text goes through
  `TextSanitizer.multiline` before it is returned, so an escape sequence split across two
  deltas is still removed. A message is cut at `maxTextBytes` (256 KiB) with `…`. The text of
  `userMessage`, `assistantText` and `notice` items is sanitized the same way.
- An `item` with a streamed item's id is the final version: it replaces the streamed one, and
  later deltas for that id are dropped. An item may replace one of another kind.
- `closeOpenItems(reason:at:)` ends a turn that died. It returns unsent text, every running
  tool call as `failed` (all its other fields kept), and one `notice` with `reason` as plain
  text (at most 200 characters). Notice ids come from a per-session counter (`notice-1`,
  `notice-2`, …), so a replay of the same events rebuilds the same ids.
- At most `maxTracked` (1 024) open streams, running tool calls and finished streams are
  followed. Past that the oldest is forgotten and stays in the store as last returned.

**`SessionReducer`** (`SessionReducer.swift`) maps one event to a `SessionDelta`. A delta holds
only what differs from the stored `SessionInfo`, so an empty delta means nothing to save.

| Event | Delta |
|---|---|
| `ready` | `conversationId`; `mode` and the model when they differ; `idle` after `errored` or `interrupted` |
| `turnStarted` | `working`, or `waitingOnMe` while a decision is pending |
| `turnEnded` | `idle`, `finishedTurn`; `needsLogin` for a `failed(.auth, …)` turn |
| `approvalCancelled` | `working` when the session waited and no decision is pending any more |
| `metrics` | merged into the session's metrics: context clamped to 0…100, non-finite values and negative costs ignored, the model name plain text of at most 80 characters |
| `background` | the full set, at most `BackgroundTaskInfo.maxTasks`; `.some(nil)` when it became empty |
| `notice(.authRequired)` | `needsLogin` |
| `exited` | `crashed` → `errored`; `endOfStream` mid-turn → `interrupted`; `requested` → no status (the host sets it). `finishedTurn` when a turn ran |

A pending decision does not keep a session waiting past its turn: a turn's end expires
pending decisions (spec §5), so `turnEnded` always idles.

**`TimelineService`** (`Sources/MCHost/Timeline/TimelineService.swift`) takes the items through
its push API:

- `ingest(sessionId:items:reset:)` stores the items and pushes them to the session's watchers
  at once, as `timeline(items, reset: false)`. With `reset` it forgets every stored item first.
- `seed(sessionId:history:)` replaces the store with the conversation so far. Watchers get it
  with `reset`, and live items ingested later follow it in order.
- A session first seen through this API is fed, not tailed: no transcript is read for it, even
  when a client watches it. The transcript tail loop stays for the tmux engine until it is
  removed.
- The usual bounds apply: at most `maxItems` (5 000) items per session, and unknown or
  oversized items are dropped. `maxMessageBytes` is now 768 KiB, so a message at
  `maxTextBytes` fits even when each character encodes as two bytes.

## Failure text

`AgentFailure.message` is the text a user reads. It is fixed for every case and never includes
the case's associated text, which may quote the agent. `versionUnsupported` adds the supported
version, passed through `TextSanitizer.plain` and cut to 64 characters.

## Tests

- `Tests/MCHostTests/Drive/DriveContractTests.swift` implements a stub of each protocol and
  checks the value types and the failure messages.
- `Tests/MCProtocolTests/StructuredWireTests.swift` covers the wire types (see
  `wire-protocol.md`).
- `Tests/MCHostTests/Drive/LiveTimelineTests.swift`, `SessionReducerTests.swift` and
  `Tests/MCHostTests/TimelineServicePushTests.swift` cover the live timeline, the reducer and
  the push API.

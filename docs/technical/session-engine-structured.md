# Session engine: structured sessions

> **Being built.** Only the driver contracts and the wire types are in `Sources/`. Nothing drives a session through them yet. This page describes each part as its code lands.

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

## Codex wire layer

This part is in `Sources/MCHost/Agents/Codex/AppServer/`. It covers JSON-RPC, the subset of the
app-server schema Octopod uses, the closed list of requests it can send, and the launch line
with its per-mode policy. An untrusted folder is always read-only. The user's hooks are on by
default. The part also holds the `0.172` version gate. No driver uses it yet. The details are
in [codex-app-server.md](codex-app-server.md).

## Updating this page

Each change that lands a part of the new engine documents that part here, in the same commit. Describe only what the code does. The design stays in the spec.

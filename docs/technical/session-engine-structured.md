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
  sleeps. A mismatch records a test issue that prints both lines.
- **Runtime.** `ScriptedRuntime.swift` builds an `AgentRuntime`. Scripts are keyed by the
  executable's file name, and every spawn gets a fresh replay. A `Recorder` keeps every launch
  spec, transport spec and transport.
- **Home guard.** `HomeGuard.swift` fails a test when a spawn's executable, working directory,
  arguments, environment or extra directories reach the real `~/.claude`, `~/.codex` or
  `~/Library/Application Support/Octopod`. `ScriptedRuntime` applies it to every spec.
- **Fake executable.** `scripts/fake-agent.py` replays the same format as a real process,
  for the end-to-end script. `python3 scripts/fake-agent.py --self-test` replays both
  handshakes against themselves.

## Updating this page

Each change that lands a part of the new engine documents that part here, in the same commit. Describe only what the code does. The design stays in the spec.

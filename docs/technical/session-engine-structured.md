# Session engine: structured sessions

> **Being built.** Only the driver contracts, the wire types and the Claude launch and wire codec are in `Sources/`. Nothing drives a session through them yet. This page describes each part as its code lands.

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
- Checked values: conversation and message ids use `LaunchRecord.isSafeId` (a new id must also
  be a UUID), model and effort use `isSafeOption`, and each folder must be an absolute path with
  no control characters (at most 64). If any value fails, `arguments` returns `[]` and
  `transportSpec` throws `launchFailed`. `transportSpec` also drops every `CLAUDE*` and
  `ANTHROPIC*` variable.
- `terminalResume` gives the hand-off command: `claude --resume <id> --permission-mode <mode>`.
- `minimumVersion` is 2.1.332.

**`ClaudeWire.swift`, `ClaudeWire+Control.swift`**: `ClaudeInbound.decode(_:)` reads one stdout
line, and it never throws.
- A line that is not a JSON object with a string `type` is `nil`.
- A type Octopod does not read, or a known type that lacks the fields it needs, is
  `unknown(type:)`.
- Ids are kept only as 1 to 128 bytes of `[A-Za-z0-9._:-]`. Lists stop at 512 items.
- Free text is kept as the agent wrote it, for the mapper to bound and sanitize.
- `ClaudeInitializeReply` keeps the catalog, the subscription type and the API provider. It has
  no field for the account's email or organisation, so neither survives decoding.

**`ClaudeOutbound.swift`** lists every message Octopod can write, as one closed enum.
- `line(requestId:)` returns one JSON line. `ClaudeJSONWriter` writes it with sorted keys and
  every control character escaped, so the line never holds a newline. It cannot fail.
- Effort is set with `apply_flag_settings {settings:{effortLevel}}`.
- An allow sends back only the permission suggestions whose destination is `session`.
- `update_settings` and `mcp_set_servers` are not cases.

Tests: `Tests/MCHostTests/Claude/` (`ClaudeLaunchTests`, `ClaudeWireTests`,
`ClaudeOutboundTests`), against redacted lines from the spike in
`Tests/MCHostTests/Fixtures/agentscript/claude/`.

## Updating this page

Each change that lands a part of the new engine documents that part here, in the same commit. Describe only what the code does. The design stays in the spec.

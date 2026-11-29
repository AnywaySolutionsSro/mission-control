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
`Tests/MCHostTests/Fixtures/agentscript/claude/`.

## Updating this page

Each change that lands a part of the new engine documents that part here, in the same commit. Describe only what the code does. The design stays in the spec.

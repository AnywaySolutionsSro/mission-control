# Session engine: structured sessions

> **Being built.** Only the driver contracts, the wire types and the subprocess transport are in `Sources/`. Nothing drives a session through them yet. This page describes each part as its code lands.

Octopod is moving from a terminal UI in tmux to each agent's structured protocol:

- Claude Code through `claude -p` with stream-json on stdin and stdout;
- Codex through one `codex app-server` per session, JSON-RPC over stdio.

Until the code is merged, the sources of truth are:

- the design: [docs/superpowers/specs/2026-11-29-structured-sessions-design.md](../superpowers/specs/2026-11-29-structured-sessions-design.md);
- the plan: [docs/superpowers/plans/2026-11-29-structured-sessions.md](../superpowers/plans/2026-11-29-structured-sessions.md);
- the spikes: [docs/research/2026-11-28-structured-sessions/](../research/2026-11-28-structured-sessions/).

The engine that runs today is described in [session-engine-tmux.md](session-engine-tmux.md).

## Driver contracts

This part is in `Sources/`. `SubprocessTransport` implements `AgentTransport` (see below). No driver implements the contracts yet, and `HostEngine` does not use them.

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

## Updating this page

Each change that lands a part of the new engine documents that part here, in the same commit. Describe only what the code does. The design stays in the spec.

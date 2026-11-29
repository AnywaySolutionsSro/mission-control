# Session engine: tmux and the TUI

> **This engine is being replaced.** Octopod will drive each agent through its structured protocol instead of a terminal UI in tmux. The design is [docs/superpowers/specs/2026-11-29-structured-sessions-design.md](../superpowers/specs/2026-11-29-structured-sessions-design.md). The replacement's page is [session-engine-structured.md](session-engine-structured.md).
>
> This page describes the engine that is in `Sources/` today. It stays short on purpose where the code is about to be deleted.

> **Sessions no longer start through this engine.** `HostEngine.startSession`, resume, recovery and quitting go through the structured drivers ([session-engine-structured.md](session-engine-structured.md#engine-integration)). `HostRuntime` starts no `HookIntake`, so no hook reaches the host. Gone from `Sources/`: `HostEngine+Lifecycle.swift` (the hook state machine), `HostEngine+TurnReconcile.swift`, `HostEngine+Background.swift` and `BackgroundTaskWatch.swift`. Claude's `SessionStart`, `PreToolUse`, `UserPromptSubmit`, `PreCompact`, `PostCompact` and `SessionEnd` hooks change nothing any more, and a transcript path or a first Codex hook is no longer kept in the store. What is left below (typing, dialogs, hooks, the status line) only acts on a session without a `drive`, which no stored session is, and is removed as its replacement lands.

## What the engine does

Each session is one agent's terminal UI running in a pane of a dedicated tmux server. The host:

- starts the agent in a tmux session;
- types the user's messages into the pane as keystrokes;
- learns what the agent does from command hooks that `mc-hook` relays;
- reads the conversation by tailing the agent's transcript file;
- reads the model, context and cost from Claude Code's status line;
- looks at the pane for dialogs that no hook covers.

Clients can also attach to the pane and show it as a live terminal.

## Parts

| Part | Files |
|---|---|
| tmux control | `Sources/MCHost/Sessions/TmuxController.swift`, `KeystrokeQueue.swift`, `Sources/MCHost/Lifecycle/TmuxController+Respawn.swift` |
| tmux lockdown | `Sources/MCHost/Sessions/TmuxLockdown.swift` |
| Launch command lines | `Sources/MCHost/Sessions/ClaudeCommand.swift`, `CodexCommand.swift`, `WorkerSettings.swift` |
| Dialogs on screen | `Sources/MCHost/Sessions/DialogTable.swift`, `DialogWatcher.swift`, `CodexDialog.swift`, `IdlePrompt.swift`, `Sources/MCHost/Engine/HostEngine+Dialogs.swift`, `HostEngine+Trust.swift` |
| Hook relay | `Sources/mc-hook/`, `Sources/MCHookKit/`, `Sources/MCHost/Engine/HookIntake.swift`, `HostEngine+CodexHook.swift` |
| Status line | `Sources/MCHookKit/StatusLine.swift` (the host ignores its reports) |
| Transcript tailing | `Sources/MCHost/Timeline/`, `Sources/MCHost/Agents/` |
| Live terminal | `Sources/MCUI/Views/TerminalPane.swift` |

## The tmux server

`TmuxController` drives one tmux server, named `mission-control` (`tmux -L mission-control`, `TerminalCommand.tmuxServer`). Every call is an argument array run through `ProcessRunning`. Nothing is passed as a shell string.

- `start(name:cwd:env:command:)` runs `new-session -d -s <name> -c <cwd> -e KEY=value … -- <command>`.
- `list()`, `kill(name:)`, `capture(name:lines:)`, `panePIDs(name:)` and `paneWidth(name:)` read or end sessions. `list()` is empty only when tmux says no server runs: "no server running", or "error connecting to … (No such file or directory)" for a socket that is not there (`TmuxController.saysNoServer`). Any other failure to connect (permission denied, a refused or foreign socket) throws: it says nothing about the sessions.
- `sendText`, `sendNow`, `sendCommand` and `interrupt` type into a pane.
- A session's tmux name comes from `SessionNaming.name(project:id:)`: the project name and the first characters of the session id. Targets are always exact (`=<name>`).

### Lockdown

Whoever attaches to a session gets a tmux client. With tmux's default key bindings a client is a shell. So the server starts with the host's own file, `tmux.conf` in the host folder, instead of the user's `~/.tmux.conf` (`TmuxLockdown`).

- There is no prefix key.
- No key table has a binding except the mouse wheel's, which scrolls the pane's history.
- After each start, `unbindRemainingTables` empties any key table the installed tmux still lists.
- `relock()` applies the file to a server that is already running when the host starts.

The host drives sessions with tmux commands, never with bound keys.

### Environment

A session gets `MC_SESSION_ID`, `MC_HOOK_SOCKET` and a `PATH` on purpose.

- `PATH` is the user's login shell's, read once by `LoginShellPath` (`Sources/MCHost/Process/LoginShellPath.swift`) and cleaned by `SessionPath`.
- `scrubPrefix` puts `/usr/bin/env -u …` in front of the command, so variables that leaked from the app's own environment do not reach the agent. `isLeakedVariable` picks them: names that start with `CLAUDE`, `CODEX`, `ANTHROPIC`, `OPENAI` or `AI_AGENT`, and names that contain `TOKEN`, `SECRET`, `PASSWORD`, `API_KEY` or `APIKEY`. Names that start with `MC_` are kept.

### Keystrokes

Everything that types into a pane runs through one `KeystrokeQueue` per session, so two inputs never interleave.

- `TmuxKey` lists the only named keys the host presses.
- Text is typed, then Enter is pressed in a separate call after `TmuxController.defaultEnterDelay` (500 ms). Text with a line break goes through a tmux buffer as one bracketed paste.
- `sendCommand` reads the screen first and types only when `IdlePrompt` says the pane shows the agent at rest. Otherwise it throws `TmuxError.screenNotReady`.
- `HostEngine.maxTextBytes` (10 240) caps a prompt or message.

## Starting an agent

`HostEngine.startSession` (`Sources/MCHost/Engine/HostEngine+Sessions.swift`) builds the command line.

**Claude Code** (`ClaudeCommand.arguments`):

```
claude --settings <host folder>/settings/<id>.json --permission-mode <mode> --session-id <id> [--model …] [--effort …] [-- <prompt>]
```

- `--session-id` makes Claude's own session id, and so its transcript's file name, the session's id.
- The settings file is written per session by `WorkerSettings.make`. It registers `mc-hook <kind>` for every hook event and as the `statusLine` command. It is never the user's own settings file.

**Codex** (`CodexCommand.arguments`):

```
codex --cd <dir> --sandbox workspace-write --ask-for-approval <policy> --no-alt-screen -c hooks.<Event>=[…] … [-m …] [-- <prompt>]
```

- Hooks are injected with `-c` for four events: `PermissionRequest`, `PreToolUse`, `Stop`, `SessionStart`. Nothing is written to `~/.codex/config.toml`.
- The hook definitions are byte-identical for every session, because Codex keys its hook trust on a hash of the definition.

The host stores the session before its hooks can fire, and rolls it back if tmux fails.

## The hook relay

`mc-hook` is the command the agent runs for each hook. All logic is in `MCHookKit`.

1. The agent runs `mc-hook <kind>` (Claude) or `mc-hook codex <Event>` (Codex) with the hook's JSON on stdin.
2. `HookRunner` (`Sources/MCHookKit/HookRunner.swift`) reads `MC_SESSION_ID` and `MC_HOOK_SOCKET` from the environment and validates the input.
3. It sends one `HookEnvelope` line to `hook.sock` (`UnixSocketHookTransport`).
4. For a permission request it waits for the `HookReply` and prints the agent's decision JSON (`HookOutput`). Every other kind is posted once without waiting.

Fail safe: any invalid input or failure prints nothing and exits 0. The agent then shows its own prompt.

- A permission request keeps one `requestId` across retries, so the host can re-attach it to the same decision. It retries an unreachable host for up to 10 minutes (`HookRunner.defaultMaxRetryDuration`).
- A Codex payload is written from model output. `CodexHookPayload` reduces it to checked fields before it is relayed.
- `HookIntake` answers a permission request at once, without a verdict: `HostEngine.handleHook` decides nothing any more, so the agent shows its own prompt. Approvals go only through the structured drivers ([rules-and-decisions.md](rules-and-decisions.md#the-decision-flow)). `DecisionWaiters`, the grace period and `HostEngine+Hooks.swift` are gone; `handleHook` lives in `HostEngine+CodexHook.swift` until the rest of this engine is removed.

`HookKind` (`Sources/MCProtocol/Messages.swift`) lists the kinds. `HostEngine.handleHook` dispatches them.

| Hook | Effect in the host |
|---|---|
| `permissionRequest` | The decision flow. See [rules-and-decisions.md](rules-and-decisions.md) |
| `notification` | `agent_needs_input` and `elicitation_dialog` set `waitingOnMe`. `idle_prompt` is ignored |
| `stop` | The session goes `idle`. A "finished" push follows unless background work still runs |
| `stopFailure` | The session goes `errored` |
| `sessionStart` | Idle unless a decision waits. The transcript path is recorded |
| `userPromptSubmit`, `preToolUse`, `preCompact` | Working, unless a decision is pending |
| `postToolUse`, `postToolUseFailure` | Working, never from idle. Background tasks are re-read |
| `subagentStart`, `subagentStop`, `postCompact` | No status change |
| `sessionEnd` | Done and marked for cleanup, unless the process goes on |
| `statusline` | Nothing: usage and metrics come from the drivers ([health-and-housekeeping.md](health-and-housekeeping.md#subscription-usage)) |

An interrupt goes to the session's driver (`HostEngine+Compose.swift`); `PostToolUse` and `PostToolUseFailure` change nothing any more.

## Dialogs the hooks do not cover

Some full-screen prompts of the TUI reach no hook. `DialogWatcher` looks at the bottom of the pane and matches it against `DialogTable`, which is tied to one Claude Code version (`DialogTable.version`).

- The host answers a launch dialog only while the session is starting and its agent has not run yet.
  - `HostEngine.launchPermit` decides this when the dialog is on the screen, not when the look begins. `DialogWatcher` asks it again before every key, so a hook that comes during an answer stops it before the next key.
  - A session that is gone (retired) gets no answer.
- A look that a hook or input overtook (`DialogState.signs` changed while the pane was read) changes nothing: it does not raise the trust card again or set `needsTerminal`. A dialog it answered is still logged.
- It never answers a trust question by itself. That becomes a card (`SessionInfo.trustPrompt`).
- It never presses a key on a Codex dialog (`CodexDialog`).
- A working session with no hook or input for `DialogTiming.stallAfter` is looked at. A screen nobody recognises sets `SessionInfo.needsTerminal`, and the UI offers the raw pane.

## The conversation

The conversation shown in the session view is read from the agent's own transcript file.

| Agent | File | Parser |
|---|---|---|
| Claude Code | `~/.claude/projects/<escaped cwd>/<session id>.jsonl` (`ClaudeTranscriptPath`) | `ClaudeTranscriptParser` |
| Codex | `~/.codex/sessions/<yyyy>/<mm>/<dd>/rollout-….jsonl`, reported by the `SessionStart` hook and checked by `CodexRolloutPath.validate` | `CodexRolloutParser` |

- `TranscriptTailer` follows one file from a byte offset. The file must be a regular file owned by this user, opened without following a symlink, in a directory under the allowed root. A line is at most 4 MiB. One poll reads at most 16 MiB.
- A `TimelineParser` turns lines into `TimelineItem`s: `userMessage`, `assistantText`, `toolCall`, `plan`. Every string is sanitised and bounded in the parser.
- `TimelineService` tails a session while at least one client watches it. It keeps at most 5 000 items per session. Every 100 ms it pushes up to 256 KiB per watcher, in `timeline` messages of at most 256 items and 32 KiB of encoded items, and no more messages than the client has room for (see [remote-link.md](remote-link.md#chunk-sizes)).
- `ClientMessage.watchTimeline(sessionId:after:)` starts the stream. The first answer has `reset: true`.
- Background work is no longer read from the transcript: a driven session's agent reports it.

The host only reads these files. It never writes under `~/.claude` or `~/.codex`.

## Reconciling with tmux

`HostEngine.maintain` runs every 5 s (`HostEngine.reconcileInterval`).

- `reconcileSessions` removes each stored session that tmux no longer has. A session younger than 30 s (`HostEngine.sessionStartGrace`) is kept, because it is stored before tmux creates it. A session that reported `SessionEnd` skips the grace. An `interrupted` session has no tmux session by definition and stays.
- `checkStalledSessions` looks at stalled panes.
- Removal expires the session's pending decisions, deletes its settings file and emits `sessionRemoved`.

## Restart, resume and model changes

Gone from this engine: restart, model and effort go through the drivers ([agents-and-lifecycle.md](agents-and-lifecycle.md#restart-model-change-and-resume)). `TmuxController+Respawn.swift` is left, with no caller in the host.

## The live terminal

`TerminalPane` (`Sources/MCUI/Views/TerminalPane.swift`) shows a session's pane with SwiftTerm. `TerminalCommand` builds the process:

- on the Studio, `tmux -L mission-control attach -t =<name>`;
- on the laptop, the same command over ssh with a TTY. With the app's key, `mc-relay` recognises exactly this command and replaces itself with `tmux attach`.

## What survives the replacement

The spec's §10 lists what is deleted. These parts are outside the session engine and are documented on their own pages: the decision store, the rules engine, the supervisor, artifacts, ports, review and git.

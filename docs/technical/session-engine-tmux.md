# tmux: terminals beside the structured engine

Every session's agent is driven through its structured protocol ([session-engine-structured.md](session-engine-structured.md)). The engine that ran each agent's terminal UI in tmux, typed into its pane and read its screen is gone (task D1). tmux is left for the terminals the user opens:

- **Open in terminal** (I4): a session's conversation handed to the agent's own TUI ([session-engine-structured.md](session-engine-structured.md#terminal-hand-off)).
- **Sign-in windows**: `login-claude`, where Claude's `claude auth login` runs ([agents-and-lifecycle.md](agents-and-lifecycle.md#signing-an-agent-in)).
- **Terminal sessions from before the update** (I7): TUIs an earlier build left running, which the host lists and ends only when the user clicks End ([session-engine-structured.md](session-engine-structured.md#lingering-sessions)).

The host types nothing into a pane and reads no pane's screen. It starts, lists and kills tmux sessions, and reads the processes in their panes.

## Parts

| Part | Files |
|---|---|
| tmux control | `Sources/MCHost/Sessions/TmuxController.swift`, `TmuxPane.swift`, `TmuxSocket.swift` |
| tmux lockdown | `Sources/MCHost/Sessions/TmuxLockdown.swift` |
| Hand-offs and sign-in windows | `Sources/MCHost/Engine/TerminalHandoff.swift`, `HostEngine+Handoff.swift`, `HostEngine+HandoffSignIn.swift` |
| Terminals from before the update | `Sources/MCHost/Engine/LingeringTerminals.swift`, `HostEngine+Lingering*.swift` |
| What the old engine left in the data folder | `Sources/MCHost/Engine/HostPaths+OldEngine.swift` |
| Live terminal | `Sources/MCUI/Views/TerminalPane.swift` |

## The tmux server

`TmuxController` drives one tmux server, named `mission-control` (`tmux -L mission-control`, `TerminalCommand.tmuxServer`). Every call is an argument array run through `ProcessRunning`. Nothing is passed as a shell string.

- `start(name:cwd:env:command:)` runs `new-session -d -s <name> -c <cwd> -e KEY=value … -- <command>`.
- `list()`, `sessionIds()`, `panes()`, `panePIDs(name:)`, `kill(name:)` and `kill(sessionId:)` read or end sessions. `list()` is empty only when tmux says no server runs: "no server running", or "error connecting to … (No such file or directory)" for a socket that is not there (`TmuxController.saysNoServer`). Any other failure to connect (permission denied, a refused or foreign socket) throws: it says nothing about the sessions.
- `serverIsAbsent()` says no server can run: no socket at `socketPaths` takes a connection.
- A tmux name is a session's `name` (`SessionNaming.name(project:id:)`): letters, digits, `_` and `-`. Targets are always exact (`=<name>`).

### Lockdown

Whoever attaches to a session gets a tmux client. With tmux's default key bindings a client is a shell. So the server starts with the host's own file, `tmux.conf` in the host folder, instead of the user's `~/.tmux.conf` (`TmuxLockdown`).

- There is no prefix key.
- No key table has a binding except the mouse wheel's, which scrolls the pane's history (copy mode), and leaving copy mode.
- After each start, `unbindRemainingTables` empties any key table the installed tmux still lists.
- `relock()` applies the file to a server that is already running when the host starts.

### Environment

A window gets the variables its caller passes on purpose and a `PATH`.

- `PATH` is the user's login shell's, read once by `LoginShellPath` (`Sources/MCHost/Process/LoginShellPath.swift`) and cleaned by `SessionPath`.
- `scrubPrefix` puts `/usr/bin/env -u …` in front of the command, so variables that leaked from the app's own environment or the server's global one do not reach the agent. `isLeakedVariable` picks them: names that start with `CLAUDE`, `CODEX`, `ANTHROPIC`, `OPENAI` or `AI_AGENT`, and names that contain `TOKEN`, `SECRET`, `PASSWORD`, `API_KEY` or `APIKEY`. Names that start with `MC_` are kept.

## Reconciling with tmux

`HostEngine.maintain` runs every 5 s (`HostEngine.reconcileInterval`). `reconcileSessions` (`HostEngine+Cleanup.swift`) lists tmux's sessions once, then:

- reconciles the terminal hand-offs with that list (`reconcileTerminals`): a terminal whose window is gone returns, and a window beside a driven session is closed;
- lists the terminals from before the update again while any are listed (`refreshLingering`).

It removes no session. A driven session's driver says when its agent is gone.

## Sessions without a drive

Every session has a `drive` since migration 18 reset the sessions, and every way of starting one stores `.structured`. A row with no drive could only come from a development build in between. The store reads it as `.structured` (`Store.sessions`, `Sources/MCHost/Store/Store.swift`), and the session is treated like any cold driven session:

- Nothing is typed into a pane or read from one, and no dialog is answered. Approvals reach its agent only through the driver's protocol.
- Its agent starts through a driver on its next input, resuming its stored conversation. That launch is refused while a terminal from before the update may run the conversation (`lingeringHold`): the user reads "This conversation is still open in the terminal session <name> from before the update. End it first." and ends that terminal from the banner. Before the first listing of tmux the launch is refused with "Octopod is still checking for terminal sessions from before the update." So two agents never run one conversation.
- It can be handed off with Open in terminal once it has a conversation, or ended with End. Its row, its conversation and its decisions are kept.

## What the old engine left in the data folder

At start, after the worktree sweep, `HostEngine.removeOldEngineFiles` calls `HostPaths.removeOldEngineFiles` (`HostPaths+OldEngine.swift`). It removes:

- each `settings/<id>.json` the terminal engine wrote per session, then the `settings` folder once it is empty;
- the hook socket `hook.sock`;
- the host folder's copy of `mc-hook`, `bin/mc-hook`.

Only this user's own files of the expected kind go: a regular file for the settings and `mc-hook`, a socket for `hook.sock`. A symlink is never followed. The host folder, `settings` and `bin` are each opened once with `O_NOFOLLOW`; the settings are listed from that descriptor (`fdopendir` on a copy), and each entry is checked and removed relative to its folder (`fstatat`, `unlinkat`). A `settings` or `bin` that is a symlink, another kind of entry, or a file that cannot be removed is left alone. The host logs how many files it removed. Nothing outside the data folder is touched, and `~/.claude` and `~/.codex` never are.

## Wire messages of the old engine

Three client messages of the terminal engine stay decodable, so an older client mid-upgrade is answered: `sendNow`, `answerTrustPrompt` and `submitLoginCode`. Each gets `ServerMessage.error("not available")` (`HostEngine.structuredUnavailable`, code `unavailable`), whatever the session, and nothing else happens. The current client sends none of them. `SessionInfo` no longer has `needsTerminal` or `trustPrompt`: an older host's session that carries either key decodes, and the key is ignored (`OldEngineSessionKeysTests`).

## The live terminal

`TerminalPane` (`Sources/MCUI/Views/TerminalPane.swift`) shows a window with SwiftTerm. `TerminalCommand` builds the process:

- on the Studio, `tmux -L mission-control attach -t =<name>`;
- on the laptop, over ssh with a TTY. With the user's own key it is the same command. With the app's key, and a host that announces `HostFeature.boundPresence`, the pane first asks for Touch ID and sends `attach <window> <seconds> <signature>`; `mc-relay` asks the host (`authorizeAttach`) and only then replaces itself with `tmux attach`. A declined prompt leaves the pane showing a refusal. With an older host the pane sends the tmux command, which that host's relay expects. See [presence-and-phone.md](presence-and-phone.md#terminal-attach).

## Removed with the old engine

Gone from `Sources/`: the keystroke queue and every way of typing into a pane (`KeystrokeQueue`, `sendText`, `sendNow`, `sendCommand`, `interrupt`, `TmuxKey`), reading a pane's screen (`capture`, `paneWidth`), the dialog watcher and its tables (`DialogWatcher`, `DialogTable`, `CodexDialog`, `IdlePrompt`, `HostEngine+Dialogs`, `HostEngine+Trust`), the stall check and the needs-the-terminal flag, the scan of panes for sign-in errors, the hook intake (`HookIntake`, `HostEngine+CodexHook`), the per-session hook settings (`WorkerSettings`, `HostPaths.writeSettings`), the TUI launch command lines (`ClaudeCommand`, `CodexCommand`), respawning a pane (`TmuxController+Respawn`), the reconcile that removed sessions tmux no longer listed, and transcript tailing in `TimelineService`. Task D2 removed the hook relay itself: the `mc-hook` program, its `MCHookKit` target and tests, the hook wire types (`HookKind`, `HookEnvelope`, `HookReply`, `HookFields`, `LifecycleReport`, `StatusReport`), `TrustPrompt`, and `mc-hook` in the bundle and its signing (`scripts/build-app.sh`).

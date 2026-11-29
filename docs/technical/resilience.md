# Resilience, relaunch and logging

The Studio runs unattended. This page covers what happens when the host, the app or the Mac restarts, how the Studio is kept awake and reachable, and what the host logs.

- Host code: `Sources/MCHost/Resilience/`, `Sources/MCHost/Logging/`, `Sources/MCHost/Engine/HostLock.swift`.
- App code: `Sources/MCUI/App/HostRuntime.swift`, `StudioResilience.swift`, `LoginItem.swift`.

## One host per folder

`HostLock` (`Sources/MCHost/Engine/HostLock.swift`) takes an exclusive `flock` on `host.lock` in the host folder.

- `HostRuntime.start` takes it before it opens the store or touches tmux.
- A second instance gets `HostLockError.alreadyRunning` and stops there. `HostRuntimeError.alreadyRunning` shows "Octopod is already hosting on this Mac."
- The kernel drops the lock if the process dies.

## Start order

`HostRuntime.start` (`Sources/MCUI/App/HostRuntime.swift`) runs these steps:

1. `HostPaths.prepare()` checks the folder.
2. `HostLock.acquire` claims it.
3. `ResilienceConfig.load` reads `resilience.json`.
4. `mc-relay` and `mc-hook` are copied into `bin/` in the host folder (`HostPaths+Replace.swift`). Sessions run the folder's copy of `mc-hook`, so it outlives the app bundle being moved or updated.
5. The engine is built from `config.json` and the store.
6. `RunMarker.previousCause()` says how the last run ended.
7. `HostEngine.start(after:)` runs. See below.
8. `ControlServer` and `HookIntake` start. If the hook socket fails, the control socket is stopped again.
9. `RunMarker.markRunning()` records that the host runs.
10. The maintenance loop, keep-awake and auto-resume start.
11. The login item is enabled, or disabled when the relaunch agent starts the app instead.

`HostRuntime.stop` marks the run clean, stops both servers and removes their sockets.

### What the engine does at start

`HostEngine.start(after:)` (`Sources/MCHost/Engine/HostEngine.swift`) runs before any client can start a session:

1. `rewriteSettings`: every stored session's settings file is pointed at the current hook binary.
2. `tmux.relock()`: the locked tmux configuration is applied to a running server.
3. `recoverSessions(after:)`: sessions tmux no longer has are removed or marked interrupted.
4. `reconcileWorkingSessions`: turns that ended while the host was down are noticed.
5. `restoreAgentState`, `sweepWorktrees`, `removeOrphanSettings`, `sweepAttachmentsIfDue`, `pruneDecisions`.
6. Every decision left pending gets a grace period, in which its hook can re-attach.

## How the last run ended

`RunMarker` (`Sources/MCHost/Resilience/RunMarker.swift`) is `run-state.json` in the host folder. It records whether the host is running and since which boot (`kern.boottime`).

| `RestartCause` | Meaning |
|---|---|
| `clean` | The last run quit cleanly on this boot, or there was no earlier run |
| `hostCrash` | The last run never quit cleanly, on this boot |
| `reboot` | The Mac restarted or lost power since the last run |

- No marker is a first run: `clean`.
- An unreadable marker is treated as a crash. That only ever offers recovery.
- Boot times are compared with 5 s of slack.

## Interrupted sessions

`HostEngine.recoverSessions` (`Sources/MCHost/Resilience/HostEngine+Recovery.swift`) looks at every stored session that tmux no longer has.

- After a `reboot`, it is marked `interrupted`.
- After a `hostCrash`, it is marked `interrupted` only when the tmux server went too, so none of its sessions is left.
- Otherwise it ended on its own and is removed.
- A session that is `done` never comes back.

An interrupted session keeps its row and its settings file. It loses its pending decisions. Approvals are asked again after a resume.

### Resume

`ClientMessage.resumeSession(sessionId:)` reaches `HostEngine.resumeInterrupted`.

- `LaunchRecord` (`Sources/MCHost/Resilience/LaunchRecord.swift`) holds what a resume repeats: the agent conversation, model, effort, working directory and extra launch arguments. It lives in the `session_launch` table and is never sent to clients.
- `ResumeCommand` (`Sources/MCHost/Resilience/ResumeCommand.swift`) builds the command line. It is an argument array and never carries a prompt. Nothing is re-sent to the agent.
- The session is claimed as `working` before tmux starts, so a second resume is refused. If tmux fails, the session is interrupted again.

With `ResilienceConfig.autoResume` on, `SessionRecovery.resumeAll` resumes every interrupted session at host start, one after the other.

## Turns that ended while the host was down

A `Stop` hook that found no host leaves the session `working`. `HostEngine.reconcileWorkingSessions` (`Sources/MCHost/Resilience/HostEngine+TurnReconcile.swift`) checks each working Claude session that tmux still runs.

- The transcript's tail says whether the last turn ended (`ClaudeTurnEnd`).
- Only when the transcript cannot tell does the pane decide.
- A session that reads as ended goes `idle`. Anything else is left as it is.

## Pending decisions across a restart

Pending decisions are in the store, so they survive a restart.

- `mc-hook` keeps retrying an unreachable host for up to 10 minutes and re-sends the same `requestId`.
- The host re-attaches the request to its stored decision.
- A decision whose hook does not come back within the grace period (10 s) expires.

The update prompt on a host tells the user how many decisions are pending (`UpdateNotice.pendingDecisions`). See [updates.md](updates.md).

## Keeping the Studio awake

`KeepAwake` (`Sources/MCHost/Resilience/KeepAwake.swift`) holds one power assertion while it is enabled and any session is `working` or `waitingOnMe`.

- The assertion is IOKit's `PreventUserIdleSystemSleep`. The Mac does not idle-sleep. The display may still sleep.
- It follows the engine's event stream (`KeepAwake.follow`).
- It is released when no session needs it, and by macOS when the process exits.
- `ResilienceConfig.keepAwake` is the switch. `HostRuntime.setKeepAwake` changes it while running.

## Starting again after a crash

Two mechanisms start the app. Only one is active at a time.

- **Login item.** `LoginItem` (`Sources/MCUI/App/LoginItem.swift`) registers the app to start at login. This is the default on a host.
- **Relaunch agent.** `RelaunchAgent` (`Sources/MCHost/Resilience/RelaunchAgent.swift`) is a per-user LaunchAgent, one plist in `~/Library/LaunchAgents` labelled `<bundle identifier>.relaunch`. It has `RunAtLoad` and `KeepAlive` with `SuccessfulExit: false`: it starts the app at login and again when it exits with an error or a signal, but not after a clean quit.
  - It needs no admin rights.
  - It is written only when the user turns it on (`ResilienceConfig.relaunchAfterCrash`) and removed when they turn it off.
  - It takes effect from the next login. Nothing is loaded at once, so no second copy starts.

`StudioResilience` (`Sources/MCUI/App/StudioResilience.swift`) is the Settings model for these switches.

## Readiness checklist

`ReadinessProbe` (`Sources/MCHost/Resilience/ReadinessProbe.swift`) reads what decides whether the Studio stays reachable: power settings (`pmset`), Remote Login (`launchctl`), Tailscale, automatic login (`defaults`) and FileVault (`fdesetup`).

- It only reads. It never changes a setting.
- Every read is a fixed command with an argument array and bounded output.
- Anything that cannot be read shows as unknown.
- FileVault reads OK only when it is off, on purpose: only then can the Mac restart and log in unattended. Both FileVault details name the trade-off (the disk is not encrypted when off).

`HostRuntime.checkReadiness` returns the `ReadinessItem`s for Settings.

## The headless host

`HeadlessHost` (`Sources/MCUI/App/HeadlessHost.swift`) runs the host without any window. `Main` in `Sources/Octopod/OctopodApp.swift` tries it first, from `LaunchOptions` (`Sources/MCUI/App/LaunchOptions.swift`). It is used by `scripts/e2e.sh`. See [testing.md](testing.md).

## Client-side resilience

The laptop's link is covered in [architecture.md](architecture.md#the-laptops-link): reconnect with backoff, the heartbeat, reconnect triggers and the offline cache.

## Logging

The host log goes to two places (`AppLog.host`, `Sources/MCUI/App/AppLog.swift`): the unified log, and the host's own files under `logs/` in the host folder.

`RotatingLogFile` (`Sources/MCHost/Logging/RotatingLogFile.swift`):

- One timestamped line per message, at most 4 096 bytes.
- A file is at most 2 MiB. Past that it becomes `<name>.1.log` and a new one starts. At most 2 files are kept.
- The folder is mode 0700.
- Writing never throws. The first failure is reported to the unified log. Later ones are not, until a write succeeds again.

`LogRedaction` (`Sources/MCHost/Logging/LogRedaction.swift`) removes what looks like a secret before a line is written:

- the value after a secret-named key (`token=…`, `"api_key": "…"`, `Authorization: Bearer …`);
- known token shapes;
- any run of 32 or more letters and digits.

Over-redacting a commit hash is accepted. Session ids and paths stay readable.

`HostEngine+Logging.swift` logs which hooks arrive and who is subscribed. It logs only kinds, ids and counts. It never logs a payload, a prompt or a path a client sent. Status-line hooks are not logged.

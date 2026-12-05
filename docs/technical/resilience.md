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
4. `mc-relay` is copied into `bin/` in the host folder (`HostPaths+Replace.swift`), from the helper folder the runtime was given (`HostRuntime.helperFolder`: the executable's folder). A runtime without a helper folder, or a folder without `mc-relay`, starts and only installs no relay.
5. The engine is built from `config.json` and the store.
6. `RunMarker.previousCause()` says how the last run ended.
7. `HostEngine.start(after:)` runs. See below.
8. `ControlServer` starts. There is no hook socket.
9. `RunMarker.markRunning()` records that the host runs.
10. The maintenance loop, keep-awake and auto-resume start.
11. The login item is enabled, or disabled when the relaunch agent starts the app instead.

`HostRuntime.stop` marks the run clean, stops the control server, removes its socket and lets go of every session's agent: an agent under a broker runs on. See [What the engine does when the host stops](#what-the-engine-does-when-the-host-stops).

### What the engine does at start

`HostEngine.start(after:)` (`Sources/MCHost/Engine/HostEngine.swift`) runs before any client can start a session:

1. `tmux.relock()`: the locked tmux configuration is applied to a running server.
2. `reattachSessions(after:)` (`Sources/MCHost/Engine/HostEngine+Reattach.swift`): the brokers are scanned and each session is re-attached, collected or left cold. See [Re-attaching at start](#re-attaching-at-start).
3. `listLingeringTerminals()`: the TUIs a build from before structured sessions left in tmux are listed, and their conversations are held. Nothing is ended. See [session-engine-structured.md](session-engine-structured.md#lingering-sessions).
4. `sweepWorktrees`, `removeOldEngineFiles` (what the terminal engine left in the data folder, [session-engine-tmux.md](session-engine-tmux.md#what-the-old-engine-left-in-the-data-folder)), `sweepAttachmentsIfDue`, `pruneDecisions`.

No agent is launched here. Agents that outlived the last run are re-attached. A cold session's agent starts when the session is next used (`HostEngine.ensureRunning`), or at once with `ResilienceConfig.autoResume`.

### Re-attaching at start

With a runtime that has brokers (`AgentRuntime.broker`, see [session-broker.md](session-broker.md#the-engines-side)), `reattachSessions` sorts what `BrokerRuntime.scan` finds (`HostEngine.plan`):

| Scan entry | Session stored | What happens |
|---|---|---|
| `live` | yes | Attached and restored (`reattach`, `ensureRunning(use: .attach)`). Its decisions are settled by the restore. |
| `live` | no | Stopped (`stopStray`): attached, `stop`, and the folder deleted only once `exited` came with no `failure()`. |
| `dead` | yes | `agentAlive` is reaped by identity (`reapAgent`), the journal is read through the restore path (`collect`), the session becomes `interrupted` with a notice, and the folder is deleted. |
| `incompatible` | yes | Drained (`drain`): `SIGTERM` by the broker's verified identity, a wait until it lets go of its folder, then a new scan, read as `dead`. |
| `unreachable`, `invalid` | yes | Left alone (`leaveUnreachable`): nothing is started, its decisions expire, it shows `interrupted` with a notice. |
| anything but `dead` | no | Kept from housekeeping (`DriveState.brokerOnly`). |

A stored session no entry speaks for is cold, as after a reboot: `recoverSessions(after:keeping:)` interrupts it if it was mid-turn and expires its decisions. Recorded processes are reaped only for sessions no broker entry speaks for (`reapOrphans(except:)`). The start waits for a housekeeping run, and housekeeping does not start while this runs (`DriveState.reattaching`).

Without brokers every stored session is cold, as before.

### What the engine does when the host stops

`HostRuntime.stop()` (`Sources/MCUI/App/HostRuntime.swift`) marks the run clean, closes the control socket and starts `HostEngine.shutdownSessions(within:)` (`Sources/MCHost/Engine/HostEngine+Shutdown.swift`).

- The app waits for it before it quits: `AppShell.prepareToQuit` calls `AppCoordinator.stopHostSessions` (`HostRuntime.stopSessions`) while `applicationShouldTerminate` holds the quit (`.terminateLater`).
- `HostRuntime.start()` waits for a shutdown that is still running before it starts a host again.
- Every live agent is let go of, all at the same time (`release`): an agent under a broker is detached (`DurableSession.detach`) and runs on; any other is stopped. `HostEngine.detachSessions()` does the same.
- It returns when all have stopped or the limit (10 s) has passed, whichever is first.
- From its first line on nothing is started. A launch that is under way stops its own agent.
- `HostRuntime.sessionsStopped()` waits for it. `HeadlessHost.run` calls it before the process exits.

A session that was mid-turn is not changed at the quit. The next start marks it interrupted.

## Orphaned agents

A host that crashes leaves its agents running. `OrphanReaper` (`Sources/MCHost/Engine/OrphanReaper.swift`) kills them at the next start.

- `HostEngine.recordProcess` stores each agent's `ProcessIdentity` after its handshake: pid, process group and start time, and the path of the program as the kernel names it then (`OrphanReaper.Probe.executable`). A process that cannot be recorded fails the launch and is stopped.
- `OrphanReaper.matches` requires all of: the pid runs; it started at the recorded time; it runs the recorded program; it leads its own process group (`pgid == pid`), as every agent the host spawns does. A pid that another program got since fails the start time.
- Start times are compared as whole microseconds (`OrphanReaper.microseconds`). A date that is not finite, negative or out of range equals nothing. A transport that could not read the start time records its own clock instead, which never equals the kernel's value, so such a process is never killed.
- A pid or group of 0 or 1, and the host's own process group, are never targets.
- A match gets `SIGKILL` for its whole group.
- `OrphanReaper.reapAgents` kills the agent a dead broker left (`BrokerScan.dead`'s `agentAlive`). It checks pid, group leadership and start time again, but not the program: the broker recorded the path it started.
- After the reap, every recorded process is forgotten. `agentExited` also forgets a process when its agent exits.

Two cases keep running, as they would after a terminal closed:

- a descendant of an agent that made its own session (`setsid`): it is in another group;
- the members of a group whose leader (the agent) is already gone: with no leader the pid cannot be checked, and a group's number alone identifies nothing.

`OrphanReaper.Probe.live` reads the system (`proc_pidinfo`, `proc_pidpath`, `getpgid`, `killpg`). `HostRuntime` passes it. An engine built without a probe gets `Probe.none`, which finds no process and kills nothing.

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

At start no stored session has an agent: a quit stops them, and a crash leaves at most orphans, which were just reaped. `HostEngine.recoverSessions` (`Sources/MCHost/Resilience/HostEngine+Recovery.swift`) therefore does two things.

- Every pending decision expires with the reason `session interrupted by a restart`, whatever session it was for. Approvals are asked again after a resume.
- A session that was `working` or `waitingOnMe` becomes `interrupted`. Its conversation is read from disk first (`seedColdHistory`), then gets a notice that says whether Octopod or the Studio restarted (`HostEngine.restartNotice`).
- Every other session keeps its status. It has no agent until it is next used, and its conversation is read from disk when a client first watches it.

The `RestartCause` only chooses the notice and the log line.

### Resume

`ClientMessage.resumeSession(sessionId:)` reaches `HostEngine.resumeInterrupted`.

- Only an `interrupted` or `errored` session is resumed. Any other is answered `session is not interrupted`.
- `HostEngine.ensureRunning` starts the agent on the session's stored conversation (`AgentLaunchSpec.Conversation.resume`). A session whose conversation never had a turn starts a new one.
- `LaunchRecord` (`Sources/MCHost/Resilience/LaunchRecord.swift`) holds what a launch repeats: the agent conversation, model, effort and working directory. It lives in the session's own row and is never sent to clients.
- Nothing is re-sent to the agent. The agent's handshake (`ready`) makes the session `idle`.
- A second resume while the first is under way waits for the same launch. The agent is spawned once.
- Resume clears the session's crash count. Three crashes within a minute stop every other start of its agent (spec §6.6).
- A conversation that is not in the timeline yet is read from the driver (`AgentSession.history`), before any live event. One that was already read from disk is kept as it is.

With `ResilienceConfig.autoResume` on, `SessionRecovery.resumeAll` resumes every interrupted session at host start, one after the other.

## Pending decisions across a restart

A pending decision of a cold, dead or unreachable session expires at start. A re-attached session keeps its decisions: the restore settles them (`settleRestore`, see [session-broker.md](session-broker.md#the-engines-side)).

The update prompt on a host tells the user how many decisions are pending (`UpdateNotice.pendingDecisions`). See [updates.md](updates.md).

## Keeping the Studio awake

`KeepAwake` (`Sources/MCHost/Resilience/KeepAwake.swift`) holds one power assertion while it is enabled and any session has a running turn: it is `working`, or `waitingOnMe` in the middle of a turn. A turn's end releases it. While no host is attached, each broker holds its own (`BrokerPower`, see [session-broker.md](session-broker.md)).

- The assertion is IOKit's `PreventUserIdleSystemSleep`. The Mac does not idle-sleep. The display may still sleep.
- It follows the engine's event stream (`KeepAwake.follow`).
- It is released when no session needs it, and by macOS when the process exits.
- `ResilienceConfig.keepAwake` is the switch. `HostRuntime.setKeepAwake` changes it while running.
- If the Studio sleeps anyway (keep-awake off, the lid, a forced sleep), request deadlines do not count the sleep: they run on `SleepSafeClock` (see [session-engine-structured.md](session-engine-structured.md#control-requests-and-deadlines)). The laptop reconnects by itself.

## Failures the user can see through

`Sources/MCHost/Engine/HostEngine+Failures.swift` holds what spec §7a rows 5–9 add. Every notice and push is in Octopod's fixed words; text of the agent's is never shown as the host's.

| Failure | What the host does | Where |
|---|---|---|
| The agent crashes | `exited(crashed)` makes the session `errored`. The conversation is kept, with one notice: "The agent stopped unexpectedly." and, when there is one, the last line of its stderr, cleaned (`TextSanitizer.plain`), cut to `maxCrashDetail` (120) and quoted after "It last wrote:". Pending decisions expire, the journal is collected and the broker folder removed. The phone gets `AttentionPush.crashedHeadline` (kind `errored`). The session's lifecycle state says `crashed` (`DriveState.crashed`, `markCrashed`) until its next agent completes a handshake (`agentRuns`); the client's crashed banner follows it. Resume starts a new broker on `Conversation.resume`. | `HostEngine+Shutdown.swift` |
| Three crashes within a minute | `CrashLoop` (`Sources/MCHost/Engine/CrashLoop.swift`) keeps at most three crash times per session; one dated after "now" (a clock that went back) is not counted. The third within `CrashLoop.window` (60 s) stops automatic starts (`refused("crash loop")`); the user's Resume clears it. | `CrashLoop.swift`, `HostEngine+Failures.swift` |
| The agent is signed out | `notice(.authRequired)` (or a turn that failed with `.auth`) flags every session of that agent (`needsLogin`) and marks the agent signed out in the inventory. The next inventory probe that finds it signed in clears the flag for all of them (`refreshInventory`); a handshake or a completed turn clears it too and marks the agent signed in. A probe that was under way when a newer state was told does not overwrite it (`AgentInventory.setLoggedIn` counts what was told). The agent that runs is not restarted. | `HostEngine+DriveEvents.swift`, `Lifecycle/HostEngine+AgentLifecycle.swift` |
| The subscription's limit | Claude's `rate_limit_event` with status `rejected` makes the window 100 %; the host-wide `usage` event carries its reset time. The turn's `result` fails it with `.usageLimit`: the session is `idle`, with the notice "The turn failed: the subscription's usage limit was reached." Nothing is sent again by itself. | `HostEngine+Usage.swift`, `HostEngine+DriveEvents.swift` |
| The disk is full | The broker says `degraded(diskFull)`; the driver tells `notice(.paused(.diskFull))`. The session is paused (`DriveState.paused`): one notice in its conversation, `SessionLifecycleState.paused`, and one push for the whole Studio (`AttentionPush.pausedHeadline`, coalesced under `diskPushKey`). A message to it is refused with "The Studio's disk is full. Sessions are paused." When the broker recovers (`paused(nil)`), a notice says the session continues. A reason the version does not know pauses too (`SessionPause.unknown`). The agent's exit forgets the pause. | `HostEngine+Failures.swift`, `HostEngine+Messages.swift` |
| The host's own event log cannot be written | `appendEvent` (used by `emit`) tells every client once with `.error(storeWriteFailed)`, logs it, and throws as before: what cannot be recorded is refused (a request is denied). The conversation keeps streaming (`TimelineService`). The next write that succeeds ends the state; a later failure tells again. | `HostEngine+Failures.swift`, `HostEngine+Events.swift` |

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

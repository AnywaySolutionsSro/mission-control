# Backlog

Ideas the owner wants built later. They are not part of any current plan and nothing here is scheduled. Each one gets a spec in `docs/superpowers/specs/` and a plan in `docs/superpowers/plans/` before work starts.

## Supervisor acts on both machines

Added 2026-11-30.

- The supervisor can act on the Studio (the host) and on the laptop (the remote machine that connects to it), not only on the Studio.
- Owner decisions (2026-11-30):
  - The supervisor can act on the laptop, not only read there.
  - Every action on the laptop needs Touch ID on the laptop.
  - The user sees one supervisor in one interface. It monitors and acts on both machines and on the projects of both.
  - Work on the laptop counts against the same supervisor budget.
  - A proposal for the laptop made while the laptop is asleep or offline waits until the laptop is back, however long that takes, until the owner acts on it or dismisses it. The Studio never runs it instead.
  - While the Studio is on, the Studio runs the supervisor (model calls, memory, scheduled work). The laptop runs it only while the Studio is off, then hands memory and spending back.
- Still open (technical, for the spec): which tools run where, and how the laptop exposes them.

## Projects on both machines

Added 2026-11-30.

- Octopod works on the Studio's projects (as now) and also on the laptop's own local projects.
- Local projects run their sessions on the laptop with the laptop's own subscription (Claude Code and Codex signed in there). Subscriptions only, no API keys.
- Owner decisions (2026-11-30):
  - The laptop works on its own projects while the Studio is shut down.
  - One list of projects and sessions, each clearly marked as on the Studio (remote) or on the laptop (local).
  - No moving sessions or worktrees between machines for now; there is no use case yet.
  - Usage meters show both machines, one row each (e.g. "Claude · Studio" and "Claude · Laptop"), even when both use the same subscription.
  - The laptop gets housekeeping for itself (updates, disk, leftovers), shown in the same Suggestions list and marked by machine.
  - A project cloned on both machines is two separate entries ("atelierhlavina · Studio" and "atelierhlavina · Laptop"), each with its own sessions, notes, goals and ideas.
  - With the Studio shut down, the supervisor still works for laptop projects: it can run from the laptop, and its memory and budget sync when the Studio is back.

## Bug: a message sent while a turn runs can go unanswered

Added 2026-11-30. Reported by the owner; not investigated or fixed yet.

- **Seen:** in a Claude session, the agent was running a long shell step (a `gh` command). The owner sent "Was it now merged?". The composer bubble showed **Delivered into the current step**, but the question was never answered, neither during the step nor after it ended.
- **Expected:** a message typed during a turn is answered: either the agent replies to it within the turn, or the turn ends and the question is taken as the next turn.
- **What "Delivered into the current step" means today:** Octopod handed the text to Claude Code during the running turn, mid-turn steering (`docs/manual/conversation-and-composer.md`, the table of composer states; `Sources/MCUI/Views/Session/PendingInputBubble.swift`).
- **Possible causes, to check:**
  - Claude Code takes a steering message as extra context and doesn't treat it as a question that needs an answer.
  - The text reaches the model only at the next tool boundary, so a single long step delays it, and the turn may end without the model addressing it.
  - Octopod marks it delivered before Claude Code has really accepted it.
- **Ideas for the fix:**
  - Show the steering message in the conversation where the agent saw it.
  - When the turn ends and the agent hasn't addressed it, offer **Ask again** or send it as the next turn automatically.
  - Let a question sent while the agent works wait for the next turn by default, so steering is a deliberate choice.

## Bug: MCP Sign in stays greyed out for a server added after the sessions started

Added 2026-11-30. Reported by the owner; not fixed yet.

- **Seen:** the owner added `atelier-admin-prod` (Claude, **This project, you**) while a Claude session in the project was running. In the **MCP servers** sheet the row shows **Needs sign-in** with **Sign in** greyed out, and the tooltip says "Start a Claude session in this project to sign in.", although a Claude session is running there.
- **Why:** `HostEngine.withLiveState` (`Sources/MCHost/Engine/HostEngine+Mcp.swift`) offers a session for sign-in only when the server is in that session's own MCP list (`compose.mcp`). That list comes from the session's catalog when it starts (`HostEngine+Catalog.swift`). A session started before the server was added never lists it.
- **Proposed fix (agreed shape, not scheduled), about 1 to 2 hours with review:**
  - **Say what is going on.** When no running session lists the server, the row says "The running Claude sessions started before this server was added" and names them, instead of "Start a Claude session in this project to sign in."
  - **Fresh lists after a change.** After a change in the sheet, Octopod asks each running session of that agent in the project for its MCP list again (Claude's `mcp_status`), so the rows are current.
  - **Restart and sign in, one click.** **Sign in** becomes **Restart "<session>" and sign in**. Octopod stops that session's Claude Code and starts it again with `--resume <session id>`, in the same project, worktree and settings (Octopod already resumes conversations this way). The conversation goes on, and the new process reads the current MCP list at start. Octopod then starts the sign-in through it (`mcp_authenticate`), and the sign-in page shows as usual.
  - **Safeguards:**
    - offered only while the session is idle; during a turn the button says to wait or to interrupt first;
    - never while an approval or question is open, so nothing is dropped;
    - the button says what will happen first;
    - from a laptop it needs Touch ID, like any session control.
  - **Not relied on:** Claude Code's `mcp_reconnect` request reconnects a server in a running session, but whether it can load a server added after the session started is unknown. The repo has no evidence and agents may not run the real `claude`. If a live check shows it works, the button can use it and skip the restart; otherwise the restart alone fixes it.
  - **Tests:** a server added while a session runs; the row's text and button; restart then sign-in on a fake agent; refused while busy, with an approval open, or without presence.
- **Related:** a server that refuses Claude Code's `localhost` sign-in callback (such as the production admin, which allows it only in `local` and `testing`) fails after the browser step. The sheet could say so when the sign-in ends in an error, and point to the claude.ai connector.

## Test gate: tests that fail only under heavy load

Added 2026-11-30, from FLK23 (`.superpowers/sdd/2026-11-29-structured-sessions/task-FLK23-report.md`). Not scheduled.

- **1-minute time limits under coverage load.** All tests start at once and wait for a thread, so under heavy load almost none ends in the first ~50 s. `TmuxControllerTests.theDefaultWaitIsARealOneThatACancelEnds` hit its limit 5 times in 60 loaded runs, and `LoginDriveTests.aCodexSignInStartingIsReplacedQuietly` once.
  - Option: cap parallel tests (`--experimental-maximum-parallelization-width`) so a test's clock starts when it really runs. The gate gets slower.
- **Other load-sensitive tests:** the housekeeping, leftover and Supervisor git suites, the `< 4 s` wall-clock check in `DurabilityEngineTests`, and `CheckProcessRunnerTests.aCheckIgnoringTermIsKilledAfterTheGrace`, whose 1 s timeout fires before `sh` writes its pid file. Each should wait on a condition, not the clock.
- **The host test helper hang** seen once (FLK22) is still unexplained; the gate now names a stalled test (`scripts/open-tests.py`). Fix it when the next stall names its test.

## Bug: "Trust this folder in Codex" can't work for a folder that isn't a git repository

Added 2026-11-30. Reported by the owner after install 13b9c6c0; not fixed yet.

- **Seen:** for `~/cad/followme` (no `.git`), **Trust** in New session ran, and the sheet then said "Codex did not record that it trusts this folder." The host log has, twice at 16:23 UTC: "Codex was asked, on the user's click, to trust a project folder: not recorded, 0 other entries changed".
- **Cause, confirmed by the owner:** running `codex` in that folder in a terminal never asks the trust question either. Codex keys trust to a git repository and doesn't record trust for a plain folder when a thread starts there. The CDX1 probe (`CodexTrustProbe`) relies on that recording. The research it was based on (`docs/research/2026-11-29-structured-sessions/probes.md`, row (b)) only used a git repository.
- **Workarounds today:**
  - run `git init` in the folder, then use **Trust this folder in Codex…**;
  - or add `[projects."<folder>"] trust_level = "trusted"` to `~/.codex/config.toml` by hand. Octopod's `CodexTrust.recordsTrust` accepts that entry.
- **Proposed fix:**
  - When the folder isn't in a git repository, don't run the probe. Say why: "Codex records trust only for git repositories."
  - Offer **Initialise git here**, using the project's git tools.
  - Or offer to add the trust entry through the Doctor's config-change card. That card is already allowed by `CLAUDE.md`: it shows the exact change, keeps a backup and runs only on the owner's click, with Touch ID from a laptop.
  - Update the confirmation text and both doc sets. Add a live check for a plain folder.
  - Tests: a plain folder offers the right choices and never runs the probe.

## Bug: the laptop's reconnect banner never says why it can't connect

Added 2026-11-30. Reported by the owner while connecting the MacBook Pro; not fixed yet.

- **Seen:** with **Studio (ssh)** set to `jakubzak@jakub-mac-studio` (a typo) and then `jakubzak@jakubs-mac-studio`, the laptop showed only "jakubzak@… · reconnecting · attempt 13" and "Decisions sync when the link is back." The Studio's host log showed no attempt at all. Entering `studio`, the owner's `~/.ssh/config` alias, connected at once.
- **Missing:** the banner and the connection card never show ssh's own error, such as "Could not resolve hostname", "Permission denied (publickey)", "Host key verification failed", or "nc: … No such file" for the socket. Without it the owner can't tell a typo from a key or socket problem.
- **Fix ideas:**
  - Keep the last ssh error (stderr, bounded and cleaned) and show it under the banner and on the connection card: "Last error: Could not resolve hostname jakub-mac-studio".
  - Add a **Test connection** button in the laptop settings that runs the same command once and reports the result.
  - Check whether **Pin your Studio** and **Use only the app's key** work with a `~/.ssh/config` alias. Host-key fetching and the pinned known-hosts file may not read the alias; say so in the form if they don't.

## Performance diagnostics: small follow-ups (from the FEEL3 review)

Added 2026-12-01. Not scheduled.

- **The frame meter adds load while on.** Its display link wakes the main thread at the screen rate even when idle (`Sources/MCUI/Views/FrameMeter.swift:47-48`). Live check 3.25 should read CPU with diagnostics off, or compare on and off.
- **Counters can grow without a writer.** When no log folder can be made, `RenderProbe.sizings` grows while diagnostics stay on (`Sources/MCUI/App/PerfDiagnostics.swift:71`). Reset once a second regardless.
- **The log line is written on the main thread** (`PerfDiagnostics.swift:74` calls `RotatingLogFile.write`). Move it to a background queue, so a slow disk can't show up as a long frame in its own log.
- **`ScrollFeelTests` 8.3 ms per-frame budget** (`Tests/MCUITests/Feel/ScrollFeelTests.swift:135`) may flake under gate load. If it does, measure the median frame.
- **From the FEEL4 review (2026-12-01):**
  - **A log folder that already exists with another mode fails silently.** If `~/Library/Logs/Octopod` has a mode other than 0700, `HostPaths.secureDirectory` refuses it and no file appears (`Sources/MCUI/App/DiagnosticsLog.swift:59`). Show a "can't write" state in Settings, or name the fix in troubleshooting.
  - **A role change keeps writing to the old folder.** The diagnostics writer's folder is fixed when the switch turns on (`AppShell.startDiagnostics`). Rebuild it when the role changes.
  - **`RowHoverTests` relies on SwiftUI internals.** It reads private `State` type names through `Mirror`. It also needs a real hover behaviour test (highlight on enter, clear on exit).

## Follow-ups from the 1.01.00 tasks (2026-12-05)

- **Bug: the reading place drifts after the sessions list hides and shows (FEEL1).** With a tall conversation, the place comes back up to 38 pt off. It reproduces on the branch before SES1, with `PanelMotionTests` in an 890 pt window. SES1 set that test's window to 640 pt to keep the height it was written for; fix the drift, then put the test back at 890 pt.
- **The composer's chip row overflows at the minimum window (960 pt) with the sessions list shown.** It needs about 530 pt in a 520 pt session, so the column overflows by about 10 pt.
- **A long table that is still streaming is parsed again in full on each update (TBL1 review M4).** Bounded by the 64 KB source limit, but untested for speed. Benchmark it, and close finished rows as they arrive.
- **`AppModel.swift` is at 797 lines,** close to the 800 limit. Split it before the next feature adds to it.
- **LOCK: leaving the app while the Touch ID prompt is up.** macOS cancels the prompt, and on return there is no automatic prompt. It fails safe; live check 3.27 confirms the behaviour on the MacBook before it changes.

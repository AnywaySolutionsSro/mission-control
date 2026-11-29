# Health and housekeeping

## The Dashboard

The Dashboard (⌘4) shows how the Studio and your subscriptions are doing.

![The Dashboard](../../Tests/MCUITests/__Snapshots__/DashboardSnapshotTests/dashboardNormal.dashboard-normal-light.png)

### Usage

Meters for **Claude weekly**, **Claude 5-hour** (when reported), **Fable weekly**, **Codex** (weekly and 5-hour, or "not available"), and the **Supervisor**'s spend against its cap. Each caption says when it resets ("resets in 2d 4h"), or "seen 5m ago", "stale" or "not reported". A meter turns amber at 70 % and red at 90 %.

The sidebar has a small usage meter too. Hover it for the numbers.

### Studio health

**CPU**, **Memory** (used, total and pressure), **Disk** (free space; amber at 85 % used, red at 95 %) and **Thermal**. The line below says how long the Studio has been up, how many sessions run, and when it was sampled, for example "Up 13d 21h · 4 tmux sessions · sampled 5 s ago". The card says "stale" when the last sample is over a minute old.

### Sessions

Each running session with how long it has run and how full its context is. A session running for over 24 hours is flagged. Costs are list prices ("≈ list price, not a bill").

## Housekeeping

AI work leaves things behind on the Studio: spare git worktrees, build folders, old scratchpads. The **Housekeeping** card on the Dashboard and on Home finds them. The scan runs on the Studio and costs nothing.

- **Scan now** scans straight away. The Studio also scans by itself, at quiet moments: about 10 minutes after the host starts, then every 6 hours, and 5 minutes after a session ends.
- The headline says how much can be freed safely, and how much disk is free.
- Each item has a kind (**Worktree**, **Build folder**, **Scratchpad** or **Other**), its size, and, if it isn't safe to remove, why ("a session is using it", "changed in the last day", "git does not ignore it: it may hold source", …).
- **Reported only** lists what Octopod measures but never removes: Claude transcripts, Codex sessions, and Octopod's own data.

![The Housekeeping card](../../Tests/MCUITests/__Snapshots__/DashboardSnapshotTests/dashboardWarning.dashboard-warning-light.png)

### What counts as safe

| Kind | Safe to remove when |
|---|---|
| Worktree | no session uses it, it isn't locked, it hasn't changed in 24 hours, it has no uncommitted work (and no file git was told not to watch), and its commits are on another branch |
| Build folder | it is a known build folder (`.build`, `build`, `DerivedData`, `node_modules`, `dist`, `.next`, `target`, `.venv`), git ignores it, and no session works in that checkout |
| Scratchpad | an agent's temporary folder, a week old, with no session in its project |

### Clean up

1. Press **Clean up safe items…**. It shows exactly what would be removed.
2. Press **Remove N items (SIZE)**, or **Cancel**.

Worktrees are removed through git, which refuses one with unsaved work. Build folders and scratchpads go to the Trash. The Studio checks every item again at the moment it removes it: an item that changed since the scan, or that a session started using, is left alone. A short message then says what was freed, for example "Freed 1.2 GB: 2 build folders, 1 worktree (1 left alone)." The card keeps the last result, for example "Freed 1.2 GB (3 removed, 1 left alone)".

The supervisor can also propose a clean-up, as a **Proposed clean-up** card. It runs only when you confirm it.

### Automatic clean-up

**Settings › Projects › Housekeeping › Clean up safe leftovers automatically** (on the Studio, off by default) lets the Studio remove the safest leftovers by itself. No model is involved and it costs nothing.

**When it runs.** About 10 minutes after the host starts, then every 6 hours, and 5 minutes after a session ends. A run waits for a quiet moment: no session working, a low load and a cool Mac. After 12 hours without one it runs anyway, at the lowest priority. When the disk is nearly full (under 10 GB or 5% free, whichever is more) it runs at once, at most once an hour.

**What is removed by itself:**

| What | When | How |
|---|---|---|
| A worktree Octopod made for a session | the session ended, no session uses it, it hasn't changed in a day, nothing in it is uncommitted or untracked (whatever your git config shows or hides, in a repository of any size), no file in it is marked for git to skip, and its commits are in another branch (and pushed, when the project has a remote) | through git; the branch is deleted only when merged. Files git ignores in the worktree go with it |
| A build folder in such a worktree | git ignores it, the worktree hasn't changed in a day | **deleted for good** (a build makes it again) |
| A build folder in your own checkout | git ignores it, no session works there, the checkout hasn't changed in a week | to the Trash |
| A scratchpad of a session Octopod ran | nothing in it changed for a week, no session runs in its project | to the Trash |

**What goes to the Trash** can be put back from the Trash in Finder. It still takes disk space until you empty the Trash.

**What is deleted for good** is only what Octopod made and can make again: build folders in its own session worktrees. A build folder inside a worktree that is itself removed goes with the worktree.

**What is never touched:** anything with uncommitted, untracked or unmerged work; a worktree with a file marked `assume-unchanged` or `skip-worktree`; anything a session uses; a worktree whose session has not ended; a link, or anything reached through one; anything on another disk or not owned by you; Claude transcripts and Codex sessions.

**What waits for your click:** worktrees you made yourself, worktrees whose commits are not pushed, build folders in a checkout you used this week, and scratchpads of `claude` runs you started in a terminal.

Every removal is written to a log that the Studio keeps for 30 days (at most 200 entries). If the log can't be written, nothing is removed.

**The summary.** A run that removed something says so once, in one quiet line: a message in the window and a silent notification, never a dialog. For example: "Freed 3.2 GB: 4 build folders, 2 scratchpads." When the disk was nearly full and some of it went to the Trash, the line ends with how much, for example "1.1 GB is in the Trash until you empty it." A run that removed nothing says nothing.

### Recent cleanups

The **Housekeeping** card and **Settings › Projects › Recent cleanups** list the Studio's recent cleanups, newest first: the last 8, then "and N more in the last 30 days". Each line shows:

- the folder, with your home folder on the Studio shown as `~` (a Studio running an older version shows the whole path);
- what it was (**Build folder**, **Scratchpad**, **Worktree**, **Cache folder**, …) and whether it was **removed automatically** or **removed by you**, and how long ago;
- its size;
- where it went:
  - **In the Trash**: restore it from the Trash in Finder;
  - **Deleted (can be rebuilt)**: a build folder Octopod made; a build makes it again;
  - **Worktree removed · its commits are in main**: git removed the worktree, and its commits are in the branch named;
  - **Put back from the Trash**.

**Worth a look** sits at the top of the list when the latest scan found things that are safe to remove but that housekeeping leaves for you (worktrees you made, build folders you used this week, …). It shows their total size. It is one entry, updated by each scan.

In Settings, before the Studio's first scan the section says so; with nothing removed in the last 30 days it says "Nothing was removed in the last 30 days." Remove them with **Clean up safe items…**, or ask the supervisor.

## Keep the Studio available

**Settings › General › Studio** on the Studio:

- **Keep the Studio awake while sessions run**: "Holds off idle sleep while any session works or waits on you. The display may still sleep."
- **Resume interrupted sessions automatically**: after a crash or a restart, each conversation continues as soon as the host starts. Nothing is sent again; approvals are asked again.
- **Restart Octopod if it quits unexpectedly**: adds a LaunchAgent for your account (no admin rights) that opens the app at login, in place of the login item, and again after a crash. It applies from your next login, and only to the installed app.

The card also shows whether Octopod opens at login.

### Remote access readiness

**Settings › General › Remote access readiness** checks what lets you reach the Studio from away: **Opens at login**, **System sleep**, **Wake for network access**, **Restart after a power failure**, **Remote Login (ssh)**, **Tailscale**, **Automatic login** and **FileVault**. Press **Check Now** (then **Check Again**).

Each item shows OK, WARNING or UNKNOWN. An item that isn't OK has a command to fix it, with **Copy**; **All power settings at once** combines the power settings. The check changes nothing.

FileVault reads OK only when it is off. This is on purpose: with FileVault on, the Studio waits at an unlock screen after a restart, automatic login is not available, and the host can't start until someone unlocks it. Both FileVault details name the trade-off: FileVault protects the Studio's disk if the Mac is stolen. Decide for yourself; a WARNING here is not a fault.

![Readiness checklist](../../Tests/MCUITests/__Snapshots__/RecoveryUITests/readinessChecklist.readiness-checklist-light.png)

## After the Studio restarts

Sessions that were running when the Studio restarted or crashed are offered back in a banner: **Recover 1 session** or **Recover N sessions**. "The Studio restarted while they ran. Resuming continues each conversation; nothing is sent again and approvals are asked again."

Press **Resume** on a row, or **Resume All**. This needs a live connection. With **Resume interrupted sessions automatically** on, this happens by itself.

![The recovery banner](../../Tests/MCUITests/__Snapshots__/RecoveryUITests/windowWithTheBanner.recovery-window-light.png)

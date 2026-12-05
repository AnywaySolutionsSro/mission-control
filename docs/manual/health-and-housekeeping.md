# Health and housekeeping

## The Dashboard

The Dashboard (⌘5) shows how the Studio and your subscriptions are doing.

![The Dashboard](../../Tests/MCUITests/__Snapshots__/DashboardSnapshotTests/dashboardNormal.dashboard-normal-light.png)

### Usage

The card has one meter for each limit an agent reports, then the **Supervisor API budget**.

- **Claude**: **Claude 5-hour**, **Claude weekly** (all models), and one weekly meter per model that Claude limits on its own, named after the model (for example **Fable weekly**). A meter shows only when Claude reports that limit.
- **Codex**: **Codex 5-hour** and **Codex weekly**, as your plan has them.
- **Supervisor API budget**: what the Supervisor spent this month on its own API key, against the cap you set in Settings. It is not a subscription limit.

Each caption says when the limit resets ("resets in 4d 20h") and how old the reading is ("as of 3m ago"). A reading older than 15 minutes is dimmed and its caption turns amber. A meter turns amber at 70 % and red at 90 %.

Some captions start with more:

- **using extra usage**: Claude's limit is used up and your account goes on with extra usage. It shows on the **Claude weekly** meter.
- **Reset early, now 3 %**: the limit's share dropped by 20 points or more before its reset time. Providers sometimes reset a limit early as a one-off. Octopod notices the drop and shows it for 12 hours. It cannot claim such a reset for you, and it shows no offers or credits.

Where the numbers come from:

- A running session of the agent reports them as it works.
- **Codex:** while none of its sessions runs and the app is connected, the Studio checks Codex itself every 5 minutes. The check starts Codex briefly with your Codex hooks turned off and asks only for its limits. No conversation starts and nothing is sent to a model.
- **Claude:** the Studio never starts Claude by itself, because starting Claude runs your SessionStart hooks, plugins and MCP servers. Between sessions its numbers age, and the caption says how old they are. Click **Refresh** at the bottom of the card, or choose **Refresh Usage** from the sidebar meters' context menu, to check now. That starts Claude briefly in an empty folder of Octopod's, which runs your SessionStart hooks, plugins and user MCP servers (not a project's); no conversation starts and nothing is sent to a model. **Refresh** checks Codex too, and works once a minute.

An installed agent that has reported nothing yet reads **not known yet**, never 0 %. So does a limit whose reset time has passed since it was read ("not known yet · reset 3m ago"), and an agent you signed out of or signed in to again: the old numbers may be another account's. Octopod cannot tell when you switch accounts in a terminal while staying signed in; click **Refresh** after doing that. An agent that is not installed has no meter.

The sidebar shows **Claude weekly** and **Codex weekly**, the same readings as the card. A stale reading shows its age under the bar. When the sidebar is collapsed, the rail shows the two numbers. Click the meters to open the Dashboard, or hover them for the details.

### Studio health

**CPU**, **Memory** (used, total and pressure), **Disk** (free space; amber at 85 % used, red at 95 %) and **Thermal**. The line below says how long the Studio has been up, how many agent processes run for your sessions, and when it was sampled, for example "Up 13d 21h · 4 agent processes · sampled 5 s ago". A session counts one process while its agent runs, and its terminal's processes while it is open in a terminal; a session whose agent is not running counts none. A Studio with an older Octopod reports its tmux sessions instead, and the line says so ("4 tmux sessions"). The card says "stale" when the last sample is over a minute old.

### Sessions

Each running session with how long it has run and how full its context is. A session running for over 24 hours is flagged. Costs are list prices ("≈ list price, not a bill").

## Housekeeping

AI work leaves things behind on the Studio: spare git worktrees, build folders, old scratchpads. The **Housekeeping** card on the Dashboard and on Home finds them. The scan runs on the Studio and costs nothing.

- **Scan now** scans straight away. The Studio also scans by itself, at quiet moments: about 10 minutes after the host starts, then every 6 hours, and 5 minutes after a session ends.
- The headline says how much can be freed safely, and how much disk is free.
- Each item has a kind (**Worktree**, **Build folder**, **Scratchpad**, **Helper folder** or **Other**), its size, and, if it isn't safe to remove, why ("a session is using it", "changed in the last day", "git does not ignore it: it may hold source", …).
- **Reported only** lists what Octopod measures but never removes: Claude transcripts, Codex sessions, and Octopod's own data.

![The Housekeeping card](../../Tests/MCUITests/__Snapshots__/DashboardSnapshotTests/dashboardWarning.dashboard-warning-light.png)

### What counts as safe

| Kind | Safe to remove when |
|---|---|
| Worktree | no session uses it, it isn't locked, it hasn't changed in 24 hours, it has no uncommitted work (and no file git was told not to watch), and its commits are on another branch |
| Build folder | it is a known build folder (`.build`, `build`, `DerivedData`, `node_modules`, `dist`, `.next`, `target`, `.venv`), git ignores it, and no session works in that checkout |
| Scratchpad | an agent's temporary folder, a week old (**Scratchpads after**), with no session in its project |
| Helper folder | never by itself: it belongs to a session you set aside (see [Sessions](sessions.md#after-the-studio-restarts)), and Octopod could not check it. It goes to the Trash only when you remove it |

### Clean up

1. Press **Clean up safe items…**. It shows exactly what would be removed.
2. Press **Remove N items (SIZE)**, or **Cancel**.

Worktrees are removed through git, which refuses one with unsaved work. Build folders and scratchpads go to the Trash. The Studio checks every item again at the moment it removes it: an item that changed since the scan, or that a session started using, is left alone. A short message then says what was removed, for example "Removed 1.2 GB: 2 build folders, 1 worktree (1 left alone; 0.8 GB in the Trash on the Studio)." The card keeps the last result, for example "Freed 1.2 GB (3 removed, 1 left alone)".

The supervisor can also propose a clean-up, as a **Proposed clean-up** card. It runs only when you confirm it.

### Automatic clean-up

**Settings › Projects › Housekeeping › Clean up automatically** (on the Studio, **on by default**) lets the Studio remove the safest leftovers by itself. No model is involved and it costs nothing. If you turn it off, it stays off; scheduled runs then only scan. The interval, the low-disk threshold, the ages and the **Never touch** folders are set on the same card (see [Settings › Housekeeping](settings.md#housekeeping)).

**When it runs.** About 10 minutes after the host starts, then every 6 hours (**Scan every**), and 5 minutes after a session ends. A run waits for a quiet moment: no session working, a low load and a cool Mac. After 12 hours without one it runs anyway, at the lowest priority. When the disk is nearly full (**Low disk below**; automatically under 10 GB or 5% free, whichever is more) it runs at once, at most once an hour.

**What is removed by itself:**

| What | When | How |
|---|---|---|
| A worktree Octopod made for a session | the session ended, no session uses it, it hasn't changed in a day, nothing in it is uncommitted or untracked (whatever your git config shows or hides, in a repository of any size), no file in it is marked for git to skip, and its commits are in another branch (and pushed, when the project has a remote) | through git; the branch is deleted only when merged. Conversation exports in its `.octopod/exports` move to the project's `.octopod/exports` first (if they can't, the worktree stays). Other files git ignores in the worktree go with it |
| A build folder in such a worktree | git ignores it, the worktree hasn't changed in a day | **deleted for good** (a build makes it again) |
| A build folder in your own checkout | git ignores it, no session works there, the checkout hasn't changed in a week (**Build folders after**), and Octopod ran a session in that checkout in the last 90 days or you listed it under **Also clean build folders in** | to the Trash |
| A scratchpad of a session Octopod ran | nothing in it changed for a week (**Scratchpads after**), no session runs in its project | to the Trash |
| The saved conversation record of a session Octopod no longer has | the session is no longer in Octopod, its agent has certainly stopped, the record is newer than Octopod's session list, and nothing in it changed for a week | **deleted for good**, with the session's leftover connection file |

**What goes to the Trash** can be put back with **Restore** in Recent cleanups, or from the Trash in Finder. It still takes disk space until you empty the Trash.

**What is deleted for good** is only what Octopod made and can make again, or no longer needs: build folders in its own session worktrees, and the saved conversation records of sessions Octopod no longer has. A record is kept while its session is in Octopod, while its agent may still run, and whenever Octopod can't tell. A build folder inside a worktree that is itself removed goes with the worktree.

**What is never touched:** anything with uncommitted, untracked or unmerged work; a worktree with a file marked `assume-unchanged` or `skip-worktree`; anything a session uses; a worktree whose session has not ended; a link, or anything reached through one; anything on another disk or not owned by you; anything in or holding a **Never touch** folder; Claude transcripts and Codex sessions.

**What waits for your click:** worktrees you made yourself, worktrees whose commits are not pushed, build folders in a checkout that changed more recently than **Build folders after**, build folders in a checkout Octopod ran no session in for 90 days and that you did not list (a project you only run keeps its `node_modules`; a project you already had joins on its next Octopod session, or when you list it), and scratchpads of `claude` runs you started in a terminal.

Every removal is written to a log that the Studio keeps for 30 days (at most 200 entries). If the log can't be written, nothing is removed.

**The summary.** A run that removed something says so once, in one quiet line: a message in the window and a silent notification, never a dialog. For example: "Freed 3.2 GB: 4 build folders, 2 scratchpads." When some of it went to the Trash it says "Removed" and how much is in the Trash, for example "Removed 3.2 GB: 4 build folders, 2 scratchpads (1.1 GB in the Trash on the Studio)." When the disk was nearly full, it ends instead with "1.1 GB is in the Trash until you empty it." A Studio running an older version says the total only, for example "Freed 3.2 GB: 6 items." A run that removed nothing says nothing.

### Recent cleanups

The **Housekeeping** card and **Settings › Projects › Recent cleanups** list the Studio's recent cleanups, newest first. The card shows the last 8, then "and N more in the last 30 days" (or "and at least N more" when the Studio could not send its whole count); Settings shows every one it received. Each line shows:

- the folder, with your home folder on the Studio shown as `~` (a Studio running an older version shows the whole path);
- what it was (**Build folder**, **Scratchpad**, **Worktree**, **Cache folder**, …) and whether it was **removed automatically** or **removed by you**, and how long ago;
- its size;
- where it went:
  - **Moved to the Trash on the Studio**: it has **Restore** and **Delete for good…** buttons (see Restoring below);
  - **Deleted (can be rebuilt)**: a build folder or cache Octopod made; Octopod makes it again;
  - **Deleted for good**: for example an **Old session log**; it can't be brought back;
  - **Worktree removed · its commits are in main**: git removed the worktree, and its commits are in the branch named;
  - **Put back from the Trash**.

**Worth a look** sits at the top of the list when the latest scan found things that are safe to remove but that housekeeping leaves for you (worktrees you made, build folders you used this week, …). It shows their total size and when the scan found them. It is one entry, updated by each scan. Remove them with **Clean up safe items…**, or ask the supervisor.

In Settings, before the Studio's first scan the section says so. It says "Nothing was removed in the last 30 days." only when the Studio said its log is empty; otherwise, with no lines, "The Studio sent no recent cleanups."

### Restoring

A line that says **Moved to the Trash on the Studio** has two buttons:

- **Restore** puts the folder back where it was. The line then says **Put back from the Trash**. Housekeeping never removes it again by itself: it is left for you to decide, and shows with the note "you put it back from the Trash: it is left for you to decide".
- **Delete for good…** asks "Delete it from the Studio’s Trash for good?". **Delete for good** removes that one folder from the Studio's Trash, and nothing else in it; **Cancel** keeps it. On the laptop it asks for Touch ID first. The line then says **Deleted for good**. This can't be undone.

After a click the line says "Working on it on the Studio…" until the Studio answers. Each button sends its request once.

Octopod acts only on the very folder it put in the Trash. If another folder now has that name in the Trash (after you emptied it, say), it refuses and touches nothing.

When it can't do it, a message says why, and the buttons come back:

- "something is already at that path": a folder or file has the same name there now. Restore never replaces anything. Move it away first, or restore from the Trash in Finder under another name;
- "it is no longer in the Trash": the Trash was emptied, or the folder was put back or deleted another way;
- "another folder has that name in the Trash now: use the Trash in Finder";
- "what is in the Trash there is not the folder that went there": the name in the Trash is a link or a file;
- "the folder it came from is gone, or is a link now": the folder it was in no longer exists, or is a link (Octopod never restores through a link);
- "a session works there: put it back when the session ends": a session works in that folder, inside it, or in the checkout that holds it;
- "it cannot be put back from here: use the Trash in Finder": its path was too long to keep whole, or it is not something housekeeping put in the Trash;
- "that cleanup is already being changed": another click on it, or on a line that names the same folder, is still running;
- "it could not be moved back (…)" or "it could not be deleted (…)", with the system's reason;
- "the sessions could not be read: nothing is put back" or "the cleanup log cannot be written: nothing is changed": try again later.

A line in the Trash that says "Restore it from the Trash in Finder" (on a line of its own) can't be put back from Octopod. Either its path was too long to keep whole (it still has **Delete for good…**), or an older version of Octopod removed it without noting which folder it was (it has no buttons).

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

## Terminal sessions from before the update

Before structured sessions, Octopod ran each session's agent in a terminal on the Studio. After the update, Octopod no longer knows those sessions, but their terminals may still run. When it starts, Octopod looks for them and shows a banner at the top of the window: **1 terminal session from before the update is still running**, or **N terminal sessions from before the update are still running**.

Each row shows the agent, the terminal's name and the folder it runs in. A terminal's agent can switch to any conversation of its folder, so while one runs, no conversation of that agent in that folder is resumed in Octopod (if Octopod can't tell the folder, none of that agent at all). A resume says "This conversation is still open in the terminal session <name> from before the update. End it first." Sessions you start new keep working.

Right after Octopod starts, until it has looked for such terminals, a resume, and a message to a session Octopod picked up again at start, say "Octopod is still checking for terminal sessions from before the update. Try again in a moment." When Octopod's terminal server isn't running on the Studio, there is nothing to look for and nothing waits.

If the look keeps failing, the banner says "Octopod can't check for terminal sessions from before the update (tmux failed)", and sessions that wait for it show a note. Press **Retry** to look again, or **Continue without checking** to resume conversations anyway (from the laptop, after Touch ID). Continuing may run a conversation twice if an old terminal still runs it.

A session you started new since Octopod last started is held only by a terminal that names its conversation. If you switch an old terminal to that conversation with `/resume`, Octopod notices only after it restarts.

If a session in Octopod already runs a conversation such a terminal may run too, the session shows a note: "The terminal session <name> from before the update may run this conversation too. Octopod holds this session until you end that terminal in the banner at the top of the window." Until then you can't write to it, fork it or open it in a terminal. Octopod stops neither agent by itself.

- **End** on a row stops that terminal and its agent. Octopod first checks that it is still the same terminal and the same process it listed; if not, it says "the terminal session changed, so nothing was ended" and shows the list as it is now.
- **End All** ends every row.
- From the laptop, End and End All ask for Touch ID first.
- The conversation stays on disk. After an End, resume it from **Session › Resume a Conversation…**.
- Nothing is ended without your click. A terminal that ends by itself leaves the list within a few seconds.

Octopod never types into these terminals and never reads their screens; anything they ask, you answer in the terminal. When it starts, Octopod also deletes what the old terminal sessions kept in its own data folder: their hook settings files, hook socket and the copy of the old hook program. Octopod no longer ships that program. Your `~/.claude` and `~/.codex` are never touched.
- The buttons need a live connection.

The same banner lists a Codex session whose agent Octopod cannot take over: its agent was started with write access in a folder that Codex no longer trusts. The row says "Codex no longer trusts this folder, so Octopod cannot take its agent over". **End** stops that agent and keeps the session; its next message starts a new agent, which follows the folder's trust as Codex records it now. If there are no terminal rows, the banner reads **1 agent Octopod cannot take over is still running**.

![The banner](../../Tests/MCUITests/__Snapshots__/LingeringUITests/bannerWithMoreRowsThanItShows.lingering-banner-light.png)

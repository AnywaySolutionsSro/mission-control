# Settings

Open Settings with ⌘, (**Octopod › Settings…**). Every page shows on both Macs. Some settings belong to the Mac you are on; others belong to the Studio and are saved there. A page that edits the Studio's settings has a **Save** bar at the bottom ("Unsaved changes. Saving applies them to the running host."). On the laptop, pages for Studio-only settings say to change them on the Studio.

While the laptop is locked, Settings shows only the lock screen.

## General

- **Appearance › Theme**: **System**, **Dark** or **Light**.
- **Appearance › Tool steps**: whether tool steps in the conversation start **Collapsed** or **Expanded**.
- **Role**: this Mac's role, and **Change Role…** (see [First run and roles](first-run-and-roles.md)).
- On the Studio, **Studio** and **Remote access readiness** (see [Health and housekeeping](health-and-housekeeping.md#keep-the-studio-available)).
- **Troubleshooting › Performance diagnostics**: off unless you turn it on. While on, Octopod writes a short summary of what the window does, once a second, to `client-perf.log`. The log's place shows under the switch, with **Show in Finder** (see [Troubleshooting](troubleshooting.md#scrolling-is-choppy-or-the-laptop-runs-hot)).

![Settings › General](../../Tests/MCUITests/__Snapshots__/SettingsViewTests/general.settings-general-light.png)

## Agents

Claude and Codex on the Studio: sign-in, updates, and defaults for new sessions. See [Agents and sign-in](agents-and-sign-in.md). Each agent's card ends with **MCP servers…**: your own MCP servers, which every project's sessions get. See [MCP servers](mcp-servers.md).

## Security

- On the laptop: **App lock** (**Lock with Touch ID**, **Lock when idle for** 1, 5, 15, 30 or 60 minutes, **Ask again before approving**) and **This app’s own SSH key** (the four set-up steps). Changing the app lock asks for Touch ID while the lock is on. With **Lock with Touch ID** off, the sidebar's **Lock Octopod** button and ⌃⌘L are not offered (see [The app lock](first-run-and-roles.md#the-app-lock-laptop)).
- On the Studio: **Authorize a laptop** and **Connected devices**.

See [Connecting the laptop](connecting-the-laptop.md) and [Touch ID before approving](approvals.md#touch-id-before-approving).

## Terminal

The typeface of the live terminal view: **Font** (the fixed-width fonts installed on this Mac; Monaco unless you pick another) and **Size** (9 to 24 points), with a **Preview**. A font that isn't installed falls back to SF Mono.

## Notifications

- **On this Mac**: **Notify me when a session waits**, **Notify me about** (a switch per kind) and **Stuck after**.
- On the Studio: **Phone push (ntfy)** and **Approve from phone**.

See [Notifications](notifications.md) and [Approving from the phone](approvals.md#approving-from-the-phone).

## Projects

- **Projects**, **Suggestions** and **Project sources**: the projects you added, the repositories your sources suggest, and the folders that suggest them (see [Projects and project sources](projects.md)).
- On the Studio, **Housekeeping** (see below and [Automatic clean-up](health-and-housekeeping.md#automatic-clean-up)).
- **Recent cleanups**: what housekeeping removed in the last 30 days (see [Recent cleanups](health-and-housekeeping.md#recent-cleanups)).
- **New sessions › Separate worktree by default** (see [Separate worktrees](git-and-review.md#separate-worktrees)).

### Housekeeping

On the Studio only. Press **Save** under the card; the running host applies the change.

| Setting | Standard | Range | What it does |
|---|---|---|---|
| **Clean up automatically** | on | on or off | Scheduled runs remove what the Studio can tell is safe. Off: they only scan. Once you turn it off, it stays off. |
| **Scan every** | 6 hours | 1 to 24 hours | How often a scan runs, at the first quiet moment. A new value counts from when the host applies it: the next scan is one new interval later. |
| **Low disk below** | Automatic | Automatic, or 5 GB steps up to the disk's size (at most 1000 GB) | Under this much free space a run starts at once. **Automatic** is the larger of 10 GB and 5% of the disk. Step down to **Automatic** to go back. |
| **Scratchpads after** | 7 days | 1 to 90 days | A scratchpad of a session Octopod ran goes to the Trash once nothing in it changed for this long. |
| **Build folders after** | 7 days | 1 to 90 days | A build folder in your own checkout goes to the Trash once the checkout hasn't changed for this long, but only in a checkout where Octopod ran a session in the last 90 days or one listed under **Also clean build folders in**. Others wait for your click. In a worktree Octopod made it is always one day, and it is deleted for good. |

**Clean up automatically** does this by itself, and nothing else:

- A worktree Octopod made goes through git once its session ended and its commits are merged (and pushed, when the project has a remote). Files git ignores in the worktree go with it, except conversation exports: they move to the project's `.octopod/exports` first.
- Build folders in those worktrees are deleted for good: a build makes them again.
- Old build folders in checkouts where Octopod ran a session (or that you list) and old scratchpads of sessions Octopod ran go to the Trash.
- Everything else waits for your click on Home.

Projects you already had join the 90-day rule on their next Octopod session, or at once when you list them under **Also clean build folders in**.

**Also clean build folders in** lists folders whose checkouts' build folders may go by themselves even when Octopod ran no session there lately: a project you edit outside Octopod. A project you only run (and never edit) is better left off, so that its `node_modules` or `.venv` stays. Add and remove folders as for **Never touch** below.

**Never touch** lists folders housekeeping leaves alone. Type a full path that starts with `/` and press **Add** (or Return), or press **Choose…** to pick a folder. **Remove** takes a folder off the list. Up to 50 folders.

- Anything inside a listed folder, or holding one, is never removed: not by a scheduled run, not by **Clean up safe items…**, not by a supervisor proposal. It shows in the Housekeeping card as "under a folder housekeeping is told never to touch".
- A listed project keeps its worktrees and its scratchpads too.
- A row that is empty, not a full path, or has `.` or `..` in it is refused with a reason. If the host's config file was edited by hand and holds such a row (or over 50 folders), the Studio runs as usual but housekeeping holds back: automatic clean-up is off, and for a bad **Never touch** row nothing is removed, not even by your click. The Housekeeping card names the row; remove it and press **Save**. A folder outside your home folder, your projects and the scratch folder (such as `/etc`) can be listed, but has no effect: housekeeping never looks there.

## Supervisor

On the Studio: **Run the supervisor**, **Suggest ideas on a schedule** (on by default: at most once a day for each active project that changed, up to $1.50 a day, never past the warning; see [Ideas the supervisor has by itself](project-page-and-supervisor.md#ideas-the-supervisor-has-by-itself)), **Briefings** (**Write a daily briefing**, on by default, up to $0.50 a day within the $1.50 a day shared with scheduled ideas; **From**, the hour, 08:00 by default; **Weekly on**, Monday by default; see [Briefings](project-page-and-supervisor.md#briefings)), **Brain**, the **Anthropic API key**, **Monthly limits**, **This period** and **Grants** (**Let me give the Supervisor grants**, off by default; turning it off revokes every grant; see [Letting the Supervisor run a plan](project-page-and-supervisor.md#letting-the-supervisor-run-a-plan)). See [Set it up](project-page-and-supervisor.md#set-it-up-on-the-studio).

**Brain** says what answers for the supervisor: its own API key, never your Claude or Codex subscription. Summaries and scheduled ideas use Haiku; chat, the doctor, ideas you ask for and briefings use Sonnet. There is nothing to choose.

**This period** shows what the supervisor spent of the monthly cap, its state, and **Unattended today**: what scheduled ideas and briefings spent today of their $1.50 a day, and how many of its 24 wakes a day for followed goals it used. The figures come from the Studio's records, so a restart does not reset them.

On every Mac, while the Studio serves grants, **Grants › Activity** lists each grant given, used, revoked and expired, newest first.

On every Mac, **Is it helping?** shows what the supervisor did for you in the **Last 7 days**, so you can turn off what does not help. **Refresh** counts again. The Studio counts it from what it already keeps; nothing is recorded for it and nothing is sent anywhere.

- One line per kind of card it proposed (**Plans**, **Sessions**, **Batches of sessions**, **Notes**, **Notes to retire**, **Grants**, **Messages to sessions**, **Session controls**): how many you accepted of those shown, with the share, how many you dismissed and how many are left (still open, or out of date). Older cards, such as git actions and approval reviews, are not counted.
- **Suggestions feed**: rows first shown in the week, and how many of them you dismissed or snoozed.
- **Board steps done**: steps of your goals whose session ended in the week.
- **Review after a session finished**: the median time from a session finishing to you opening its review, and over how many sessions.
- **Supervisor turns**: how many times it answered, and what that cost of the API key.
- **Offered less**: a kind of card you accepted under 30% of over two weeks (at least 4 shown). Its line is orange, and the supervisor now proposes it only when you ask for one or the case is clear.

The weekly briefing ends with the same figures, under **Counted by Octopod**.

On every Mac, **Suggestions**:

- **Notify me of urgent suggestions** (on by default): a security update for macOS, or the disk nearly full, at most once for each and once a day for each kind. It belongs to this Mac.
- Every **Don't suggest this again**, with **Suggest Again** to undo it. These are the Studio's, the same on every Mac. See [Suggestions](suggestions.md#dismiss-snooze-and-mute).

## Updates

- **Check for updates automatically**: once a day. You are always asked before anything installs.
- **Check Now**: looks for a newer release straight away.

See [Installing and updating](installing-and-updating.md#updates).

## Settings outside the app

The Studio keeps its own settings in `config.json` in `~/Library/Application Support/Octopod/`, a private folder. The Settings window edits it for you. If you edit the file by hand, restart Octopod afterwards.

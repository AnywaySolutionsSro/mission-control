# Settings

Open Settings with ⌘, (**Octopod › Settings…**). Every page shows on both Macs. Some settings belong to the Mac you are on; others belong to the Studio and are saved there. A page that edits the Studio's settings has a **Save** bar at the bottom ("Unsaved changes. Saving applies them to the running host."). On the laptop, pages for Studio-only settings say to change them on the Studio.

While the laptop is locked, Settings shows only the lock screen.

## General

- **Appearance › Theme**: **System**, **Dark** or **Light**.
- **Appearance › Tool steps**: whether tool steps in the conversation start **Collapsed** or **Expanded**.
- **Role**: this Mac's role, and **Change Role…** (see [First run and roles](first-run-and-roles.md)).
- On the Studio, **Studio** and **Remote access readiness** (see [Health and housekeeping](health-and-housekeeping.md#keep-the-studio-available)).

![Settings › General](../../Tests/MCUITests/__Snapshots__/SettingsViewTests/general.settings-general-light.png)

## Agents

Claude and Codex on the Studio: sign-in, updates, and defaults for new sessions. See [Agents and sign-in](agents-and-sign-in.md).

## Security

- On the laptop: **App lock** (**Lock with Touch ID**, **Lock when idle for** 1, 5, 15, 30 or 60 minutes, **Ask again before approving**) and **This app’s own SSH key** (the four set-up steps). Changing the app lock asks for Touch ID while the lock is on.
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
- **New sessions › Separate worktree by default** (see [Separate worktrees](git-and-review.md#separate-worktrees)).

### Housekeeping

On the Studio only. Press **Save** under the card; the running host applies the change.

| Setting | Standard | Range | What it does |
|---|---|---|---|
| **Clean up automatically** | on | on or off | Scheduled runs remove what the Studio can tell is safe. Off: they only scan. Once you turn it off, it stays off. |
| **Scan every** | 6 hours | 1 to 24 hours | How often a scan runs, at the first quiet moment. A new value counts from when the host applies it: the next scan is one new interval later. |
| **Low disk below** | Automatic | Automatic, or 5 to 1000 GB | Under this much free space a run starts at once. **Automatic** is the larger of 10 GB and 5% of the disk. Step down to **Automatic** to go back. |
| **Scratchpads after** | 7 days | 1 to 90 days | A scratchpad of a session Octopod ran goes to the Trash once nothing in it changed for this long. |
| **Build folders after** | 7 days | 1 to 90 days | A build folder in your own checkout goes to the Trash once the checkout hasn't changed for this long. In a worktree Octopod made it is always one day. |

**Never touch** lists folders housekeeping leaves alone. Type a full path that starts with `/` and press **Add** (or Return), or press **Choose…** to pick a folder. **Remove** takes a folder off the list. Up to 50 folders.

- Anything inside a listed folder, or holding one, is never removed: not by a scheduled run, not by **Clean up safe items…**, not by a supervisor proposal. It shows in the Housekeeping card as "under a folder housekeeping is told never to touch".
- A listed project keeps its worktrees and its scratchpads too.
- A row that is empty, not a full path, or has `.` or `..` in it is refused with a reason. A folder outside your home folder, your projects and the scratch folder (such as `/etc`) can be listed, but has no effect: housekeeping never looks there.

## Supervisor

On the Studio: **Run the supervisor**, the **Anthropic API key**, **Monthly limits** and **This period**. See [Set it up](project-page-and-supervisor.md#set-it-up-on-the-studio).

## Updates

- **Check for updates automatically**: once a day. You are always asked before anything installs.
- **Check Now**: looks for a newer release straight away.

See [Installing and updating](installing-and-updating.md#updates).

## Settings outside the app

The Studio keeps its own settings in `config.json` in `~/Library/Application Support/Octopod/`, a private folder. The Settings window edits it for you. If you edit the file by hand, restart Octopod afterwards.

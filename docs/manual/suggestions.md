# Suggestions

The supervisor keeps a quiet list of things you may want to do: outdated packages, agent and macOS updates, a nearly full disk, problems in the agents' setup, clean-up to review, its own ideas, news of the goals you follow, and the daily briefing. What it checks, and how often, is in [Suggestions it finds by itself](project-page-and-supervisor.md#suggestions-it-finds-by-itself).

Nothing here acts by itself. Every update, every dismissal and every mute is your click or key.

## Where you see them

- **Home** has a **Suggestions** card under **Usage**. It lists everything, urgent first, then soon, then the oldest. It shows at most 50; under them, "12 more, shown as you clear these" counts the rest. With nothing to suggest it says "Nothing to suggest right now."
- **A project page** shows its own **Suggestions** above **Ideas**, only when it has any: problems in that project's agent setup. The project's ideas stay in **Ideas**.
- **The sidebar** shows the number on **Home**, as a quiet count.

A new suggestion only changes the count and the list. It never opens anything, never shows a sheet and never takes the keyboard from what you are typing.

## Each row

A row shows the kind (Homebrew, npm, pnpm, pip, Agent, macOS, Disk, Setup, Clean-up, Idea, **Next step** or **Review** for a goal you follow: see [Following a goal](project-page-and-supervisor.md#following-a-goal), and **Briefing**: see [Briefings](project-page-and-supervisor.md#briefings)), the title and a detail such as "14.1.0 → 14.1.1 (Homebrew)". A red icon is urgent, an amber one is soon.

The button on the right does one thing:

| Button | What happens |
|---|---|
| **Update…** (a package) | Shows the exact command first, for example `/opt/homebrew/bin/brew upgrade --formula ripgrep`, and says what runs with it. **Run Update** runs it; **Cancel** puts it away. See [What an update does](#what-an-update-does). |
| **Update…** (Codex) | Says it updates Codex on the Studio and restarts its idle sessions. **Run Update** starts it, the same as **Update** in **Settings › Agents**. |
| **Copy Command** (a Homebrew cask) | Copies the command, and the row shows **Copied**. Octopod never updates a cask: it may ask for an administrator password. Paste it into Terminal yourself. |
| **Open Software Update** (macOS) | Opens Software Update on the Studio. Nothing is installed. |
| **Review Clean-up** (disk, clean-up) | Goes to Home's **Housekeeping** card. Nothing is removed until you confirm there. |
| **Open Doctor** (a setup problem) | Opens the supervisor panel in Doctor mode with a first message about the problem. You send it. |
| **Open Idea** | Opens the idea's project page with that idea in view: its card is outlined, its rationale shows in full, and the keyboard is on it, so `s` opens the start picker (once its prompt is shown in full, see [Ideas](project-page-and-supervisor.md#ideas)). If the page is still loading its ideas, the idea shows as soon as they arrive; if you have moved to another field or list meanwhile, the keyboard stays there. If the idea is gone (dismissed, for example), "That idea is no longer on the project page." says so. If the supervisor isn't set up, "The supervisor isn’t set up, so its ideas can’t be shown." If the ideas don't arrive within 20 seconds, "The project’s ideas did not load, so the idea could not be shown." |

A warning such as "Codex 0.180 is not supported by this Octopod" has no button.

The **⋯** menu on each row has **Snooze for a Day**, **Snooze for a Week**, **Dismiss**, **Don't suggest this again** and **Don't suggest any …** (for example "Don't suggest any npm updates"). On an idea, **Don't suggest ideas for this project** replaces **Don't suggest this again**.

## Dismiss, snooze and mute

- **Dismiss** hides the row. It comes back only when its facts change: a newer version, a different problem.
- **Snooze** hides it for a day or a week. Snoozing an idea also pauses the supervisor's own ideas for that project while the snooze lasts.
- **Ideas are snoozed and muted from Home's Suggestions**, on the idea's row (`s`, `S`, or the **⋯** menu). The project page's idea cards have only **Dismiss**.
- **Don't suggest this again** stops suggestions about that package (or that project's ideas). **Don't suggest any …** stops the whole kind. Muting ideas as a kind stops the supervisor's own ideas for every project.

Rows leave at once. If the Studio refuses (for example the item is already gone), the rows that request hid come back; others stay hidden. Mutes are listed in **Settings › Supervisor › Suggestions**, where **Suggest Again** undoes each one.

## The keyboard

Click a row to give the list the keyboard. Then:

| Key | Does |
|---|---|
| `j` / ↓ | Next row |
| `k` / ↑ | Previous row |
| Return | The row's button. On **Update…**, the first Return shows the command; the second runs it |
| `d` | Dismiss |
| `s` | Snooze for a day |
| `S` (⇧S) | Snooze for a week |
| Escape | Put a shown command away; pressed again, leave the list |

After a dismissal or snooze, the next row takes the keyboard. When the last row leaves (yours or the Studio's update of the list), the window takes the keyboard back. Keys held with ⌘, ⌥ or ⌃ still go to the window. Moving needs no connection; acting waits for the Studio.

Clicking a suggestion's notification opens Home with the keyboard on its row.

## What an update does

Only Homebrew formulae and global npm, pnpm and pip (`--user`) packages can be updated from a row.

- **Before it runs**, the row shows the exact command. If the list changes that row while it is shown (newer versions, another command), the command is put away and nothing is sent: press Return again to see the new one. It runs on the Studio as you, without an administrator password. The package's own install scripts run too, as they would in Terminal: npm and pnpm lifecycle scripts, a pip build, a Homebrew formula.
- **On a laptop**, **Run Update** and **Open Software Update** ask for Touch ID first when this Mac has an approval key. If you cancel, nothing is sent.
- **The Studio checks again.** It looks at the package's versions again and runs nothing if they changed since the row was drawn: the row then says "Not run: the versions changed; the list was refreshed".
- **One at a time.** While one update runs, another row's **Run Update** says "Not run: another update is running". The running row keeps its log.
- **The log** streams into the row: the newest lines in a box that does not grow. **Show all N lines** opens the last 200 lines.
- **The end** is a chip: **Updated**, **Failed · exit status N**, **Stopped after 15 minutes**, or **Not run:** and the reason. An updated package leaves the list; its row stays until you dismiss it (`d`), so you can read the result.
- If the link drops while an update runs, the row says "Link lost: it may still be running on the Studio".
- If the Studio does not answer within a minute of sending, the row offers its **Update…** again.
- **Open Software Update** is sent once; pressing it again within 5 seconds does nothing.

## Notifications

Only urgent suggestions notify: a security update for macOS, or the Studio's disk under half the low-disk threshold. Each one notifies at most once, and each kind at most once a day, even after you restart Octopod. Clicking the notification opens Home on that row. Everything else waits quietly.

Turn them off with **Notify me of urgent suggestions** in **Settings › Supervisor › Suggestions** (on by default). **Notify me when a session waits** in **Settings › Notifications** turns them off too. Both belong to each Mac.

# Finding your way around

Octopod's window is the same on the Studio and on the laptop.

## The sidebar

The sidebar on the left lists the areas, then your projects, then the connection to the host.

| Area | Shortcut | What it shows |
|---|---|---|
| **Home** | ⌘0 | An overview: what needs you, sessions, usage, housekeeping and projects. |
| **Inbox** | ⌘1 | Everything waiting on you. Its count turns amber when anything waits. |
| **Sessions** | ⌘2 | The running sessions, and the open one. |
| **Decided for you** | ⌘3 | Recent decisions made without you (by a rule, or on expiry), with why. |
| **Supervisor** | ⌘4 | The supervisor's own page: goals and plans of every project, its memory, its thread and its suggestions. |
| **Dashboard** | ⌘5 | Usage, Studio health, sessions and housekeeping. |

Below the areas, **Projects** lists your projects with a count of live sessions. Click one to open its [project page](project-page-and-supervisor.md).

Above **Keep sidebar open**, the sidebar shows a usage meter for each installed agent: **Claude weekly** and **Codex weekly**. A reading Octopod has not had yet reads **not known yet**, and an old one shows its age. Click it to open the Dashboard (see [Usage](health-and-housekeeping.md#usage)).

The sidebar collapses to a narrow rail. Hover it to peek at it, or keep it open with **Keep sidebar open** at its bottom, **View › Keep Sidebar Open**, or ⌃⌘S. When you turn **Keep sidebar open** off with the pointer on the sidebar, it stays open beside the content until you move the pointer away; then it folds and the content widens with it. An open conversation keeps your place while it moves.

The theme switch in the sidebar picks **System**, **Dark** or **Light**.

On the laptop, while the app lock is on, **Lock Octopod** sits above **Keep sidebar open** (a lock icon in the rail). It locks the app at once; see [The app lock](first-run-and-roles.md#the-app-lock-laptop).

![The sidebar](../../Tests/MCUITests/__Snapshots__/SidebarSessionsViewTests/expandedWithTheCurrentProjectOpen.sidebar-current-project-light.png)

## Search

The search field (**Search sessions, commands**) filters the cards and sessions. Press `/` or ⌘F to jump to it, and Escape to clear it.

## Home

Home starts with a row of counts: **Approvals**, **Questions**, **Sessions**, **Working** and **Projects**. Then:

- **Needs you**: the cards waiting on you. When there are many, it ends with "N more in the Inbox".
- **Sessions**: the running sessions. Click one to open it.
- **Usage**: the same meters as the Dashboard.
- **Suggestions**: the supervisor's quiet list of updates, problems and ideas (see [Suggestions](suggestions.md)). Its count shows on **Home** in the sidebar.
- **Housekeeping**: the same card as the Dashboard (see [Health and housekeeping](health-and-housekeeping.md)).
- **Projects**: your projects. Click one to open its page.

When the window is wide enough, the supervisor panel sits docked on the right of Home.

![Home](../../Tests/MCUITests/__Snapshots__/HomeSnapshotTests/homePopulated.home-populated-light.png)

## Inbox

The Inbox lists everything that waits on you, oldest first, with a line such as "3 waiting on you · oldest blocked 4m". When nothing waits it says **All clear**.

The cards are of several kinds:

- approvals: see [Approvals](approvals.md);
- questions: see [Questions and plans](questions-and-plans.md);
- other things a session needs: an error, an expired login, a usage limit, a screen only the terminal can answer, a finished turn, or a session that seems stuck. See [Notifications](notifications.md#what-counts-as-needing-you).

The filter at the top shows **All**, **Approvals** or **Other**, each with its count. The x on a card that isn't an approval dismisses it.

Move through the cards with `j` and `k` (or the arrow keys). Press Return or `o` to open the card's session, and `p` for its project page.

## Sessions

The Sessions area lists the running sessions beside the open one. Pick a session to watch it live, send it text or interrupt it. See [Sessions](sessions.md).

The page's title, its count, search and **New session** sit on one slim line. Under it, the open session has a one-line header, its notices, the conversation and the composer, and on the right the inspector (⌃⌘I): the session's agents, plan, changes, artifacts, ports, context and usage, and MCP servers. On a narrow window the inspector opens over the conversation instead. See [The inspector](sessions.md#the-inspector).

## Decided for you

This area shows the recent decisions that were made without you: the request, the outcome, who decided it and when. The decider reads **rule · NAME** when a rule allowed or denied the request without asking, and **host** when a request expired unanswered. What you decide yourself, in the app or from the phone, is not listed here.

When nothing has been decided for you yet, the area says "Nothing decided for you yet".

## Supervisor

The supervisor's page: see [The Supervisor page](project-page-and-supervisor.md#the-supervisor-page). ⌘4 opens it with the keyboard in its message field. Goals or memory sit in a narrow column on the left, the supervisor's thread in the wide middle column and the suggestions on the right. ⌃⌘G hides or shows the left column; on a narrow window it and the suggestions (⌃⌘U) show over the thread instead.

## Dashboard

See [Health and housekeeping](health-and-housekeeping.md#the-dashboard).

## The command palette

⌘K (or **Go › Command Palette…**) opens the command palette in every area. Over a session it lists that session's commands first. Anywhere else it lists the supervisor's rows; type to find a session or a project to go to. When what you type matches nothing, the first row offers **Ask the Supervisor: …**, and ⌥Return sends what you typed to the supervisor. See [Asking from anywhere](project-page-and-supervisor.md#asking-from-anywhere).

## The menu bar

Octopod also has a menu bar item: the small octopus mark, the same one beside the app's name in the window. It takes the menu bar's colours in light and dark mode. When something waits on you, the number of waiting cards appears next to it. Click it to open the menu. It shows **All clear** or "N waiting on you", and lists the waiting cards:

- an approval has Deny (x) and Approve (✓) buttons, or **Open** when the command can't be shown in full there;
- a question has **Answer**, which opens it in the window.

**Open Octopod** brings up the window. While the laptop is locked, the menu shows only "Locked. Open the app to unlock." While offline it says "offline · sent when reconnected" or "offline · decisions paused".

![The menu bar](../../Tests/MCUITests/__Snapshots__/ViewSnapshotTests/menuBar.menubar-light.png)

## Toasts

Short messages appear at the bottom of the window: a confirmation such as "Sent to NAME", or a reason something wasn't done, such as "Not connected to the host — couldn’t send."

Removing a project source or dismissing an idea shows a toast with **Undo**. The change shows at once but is sent only when the toast closes, so **Undo** takes it back with nothing sent. ⌘Z does the same while the toast shows, unless a text field or an artifact's web preview has the keyboard, an input method is composing, or the New session panel is open: there ⌘Z undoes your typing as usual. What has the keyboard counts at the moment you press ⌘Z. The toast stays about 8 seconds, longer while the pointer is on it, but never more than 30 seconds. Closing it, another toast and closing the window send the change at once. Quitting Octopod sends it too. While connected, Octopod waits up to 2 seconds for the Studio's answer, then quits; if the Studio hasn't answered by then, the change may not have been made. When not connected, Octopod quits at once and the change is not made. If the Studio can't be reached, the change is undone and a message says so. Settings shows its toasts in its own window.

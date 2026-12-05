# Sessions

> **Being rebuilt.** How sessions run is being rebuilt; see the [structured sessions design](../superpowers/specs/2026-11-29-structured-sessions-design.md). Today each session is the Claude Code or Codex terminal app running in tmux on the Studio. The app already has the new controls this page describes under **Panels**, **Rewind and fork** and **Stop**, but the Studio does not carry them out yet: until a later update of the Studio side does, they answer "The host reported an error."

A **session** is one Claude Code or Codex conversation working in one project on the Studio. Sessions keep running when you close the window, and when the laptop sleeps or goes offline.

## Start a session

Press ⌘N, **New session** in the window, or **File › New Session**. The New session panel opens with **New** selected.

With a session or a project page on screen, the panel opens on that project at **First prompt**: type the prompt and press Return. Shift-Tab goes back to the other steps (Name, Permissions, Agent, Project). Anywhere else it opens at **Project**, on the last project you used. Right after connecting, before Octopod has the Studio's project list, it also opens at **Project**. **Resume** starts with the project on screen highlighted.

![New session](../../Tests/MCUITests/__Snapshots__/ViewSnapshotTests/newSessionComposer.new-session-light.png)

Work through the steps in order. Return moves to the next step, every step included; Tab and Shift-Tab move between steps; ⌘Return starts from any step.

1. **Project**: pick it with the arrow keys (or `j` and `k`), or type the start of its name to jump to it. With no projects yet, the panel offers **Add project…**.
2. **Agent**: Claude or Codex, with ← → or `1`–`2`. This step appears only when both are installed.
3. **Permissions**: **Rules engine**, **Accept edits**, **Plan** or **Allow everything**, with ← → or `1`–`4`. A digit picks the mode and moves on. See [Permission modes](approvals.md#permission-modes).
4. **Name** (optional): type a name, or leave it empty. Return moves on to the prompt; a name Octopod can't use is explained under the field first.
5. **First prompt** (optional): "What should Claude work on? (optional)". Return starts; Shift-Return adds a line.

Press **Start session** (⌘Return), or **Cancel** (Escape). Clicking outside the panel also cancels.

**Options** (click to open) shows the model, the effort and **Separate worktree** (see [Separate worktrees](git-and-review.md#separate-worktrees)). Each starts on **Default**.

A first prompt must not start with "-" and must have at least two words: the chosen agent would read the first as an option and a single word as a command. The message under the prompt names that agent, for example "Write at least two words: Codex reads a single word as a command."

Octopod remembers the last project and the permission mode. The agent, model, effort and worktree start from your defaults in Settings each time (see [Agents and sign-in](agents-and-sign-in.md#defaults-for-new-sessions)).

From the laptop, starting in **Accept edits**, **Plan** or **Allow everything** asks for Touch ID.

After **Start session** the panel stays open, showing **Starting…**, until the Studio answers. When the session starts, the panel closes and the session opens. When it can't start, the panel stays as it was, with the name, the first prompt and your choices, and says why above the buttons, for example "Codex doesn't trust ~/work/demo, so it refuses Allow everything there." Change what you need and start again. If the connection drops while it waits, it says "The link to the Studio dropped before it answered. Look in Sessions before you start again."

### Codex and folders it doesn't trust

Codex runs **Allow everything** only in a folder it trusts. With Codex and a project picked, the panel asks the Studio whether Codex trusts that folder. While **Allow everything** is picked in a folder Codex doesn't trust, the Permissions step says **Codex doesn't trust this folder yet** and **Start session** is off. You can:

- **Use Rules engine instead**: picks **Rules engine**. **Rules engine**, **Accept edits** and **Plan** start in any folder; in a folder Codex doesn't trust, Codex reads only and asks before every change.
- **Trust this folder in Codex…**: the panel shows exactly what changes, for example "Codex will record that it trusts ~/work/demo.", with the folder's full path under it, and says: "Codex will load this folder's own settings, including any MCP servers it defines, now and in every later session. Every later Codex session in this folder may then run without asking. Trust only folders you trust." Press **Trust** (from the laptop, Touch ID for that folder) or **Cancel**. The Studio asks Codex itself to record it; Octopod doesn't edit Codex's settings. To do that, the Studio has Codex open the folder once, without sending it any message: Codex then loads the folder's settings, and may start the MCP servers they define, as it does in a session. **Allow everything** becomes available once the Studio reads the trust back. If Codex didn't record it, the note says "Codex did not record that it trusts this folder." If Codex recorded trust for another folder too, Octopod names it, for example "Codex also recorded trust for other folders: ~/work.": in the note, or, when the folder is now trusted and the note has gone, once in a message at the bottom of the window.
- Octopod doesn't ask Codex to trust your home folder, the whole disk or a system folder; a folder whose path goes through a link (add the folder it points to as a project instead); or a folder inside a Git repository that isn't the repository's own top folder ("This folder is inside the Git repository at ~/work. Codex trusts a repository as a whole: trust it from that project.").

If the trust can't be checked (for example "Codex is not installed or not signed in on the Studio."), **Allow everything** stays off; press **Check again**. With **Separate worktree** on, the note says **A new worktree is a folder Codex doesn't trust yet**: turn **Separate worktree** off under **Options**, or use the Rules engine.

![Codex doesn't trust this folder yet](../../Tests/MCUITests/__Snapshots__/FolderTrustSnapshotTests/untrustedFolder.trust-untrusted-light.png)

Claude asks no such question: nothing is checked for it. A Studio with an older Octopod checks nothing either, and the panel closes as soon as you start.

## Name a session

A session starts with a generated name (its tmux name). To give it your own:

- click the name in the session header, or press ⌘⇧R, or choose **Session › Rename Session…**;
- type the name; Return or clicking away saves, Escape cancels.

A name is at most 60 characters, on one line. An empty name goes back to the generated one. Renaming needs the connection: offline you get "Not connected: the session keeps its name". An ended session can't be renamed.

![Renaming a session](../../Tests/MCUITests/__Snapshots__/SessionNameSnapshotTests/theHeaderRenameField.session-header-rename-light.png)

## Watch and switch sessions

Pick a session in **Sessions** (⌘2), on Home, on a project page, or in the sidebar.

The **Sessions** title, the number of sessions, search and **New session** sit on one slim line at the top of the page.

The session header is one line. From left to right:

- the button that hides or shows the sessions list;
- the name (and the short id, when you named the session);
- the status: **idle**, **waiting on you**, or **working · STEP** with the plan's current step;
- the agent, the permission mode, and **N agents** while subagents or background tasks run (a click opens the Agents view);
- the project and its branch;
- the model and how full the context is ("claude-opus-5-5 · 14% context");
- **Interrupt** (⌘.);
- the inspector button (⌃⌘I, see [The inspector](#the-inspector));
- **…**: **Rename**, **Open in terminal** (or **Return to Octopod**), **Review changes (N)**, **Ports**, **Artifacts**, and the session's panels (see [Panels](#panels));
- **End session**.

The header never wraps. When the window is narrower, it leaves out the model and context first, then the project and branch, then the agent and permission mode, and last the words on **Interrupt** and **End session** (their icons stay; hover them for their names). Whatever it leaves out is listed at the top of the **…** menu.

Switch sessions without the mouse:

- ⌃Tab and ⌃⇧Tab (or ⌘] and ⌘[): next and previous session, in the sidebar's order, wrapping. From a project page they open that project's first or last session;
- ⌥⌘1 to ⌥⌘9: the first to ninth session in the sidebar's order;
- ⌘Return: the session's oldest approval, or the next session that needs you;
- the chevron beside the name lists the project's other sessions.

The button at the left of the session's header hides or shows the sessions list. The session widens into the room the list leaves, or narrows to give it back, in one smooth motion. The **Sessions** title, search and **New session** stay. You keep your place: the message you were reading stays where it was, and a conversation that was following new messages keeps following. When the session widens, its text settles to the new width as the motion ends; when it narrows, the text fits the new width from the start, so nothing is cut off. With Reduce Motion on, the list simply appears or goes.

## Interrupt

**Interrupt** (⌘.) stops the agent's current turn; the session stays. It is in the session header. Octopod sends the agent an Escape key and shows "Interrupt sent to NAME". Escape also interrupts, as in the agent's own terminal: with nothing open to close and the keyboard in the composer or on the conversation, Escape interrupts a working agent. Escape first closes whatever is open (a list, the palette, a sheet, a question bar). On an approval card it only leaves the card.

## Notices

Above the conversation, notices say what you should know before you type. Each is one slim line: an icon, its title and the start of its message, its button, and **×**. Hover the line for the whole text, or click the text to show all of it. **×** puts the notice away until it changes (for example, another MCP server needs a sign-in) or clears: if the same problem comes back later (the agent crashes again), the notice shows again. It also comes back when you start Octopod again. A notice never takes the keyboard from the composer and never moves the conversation.

| Notice | When | Button |
|---|---|---|
| **The Studio's disk is full** | The Studio paused the session because it can't save the session's record. Nothing is lost. Free some space on the Studio and the session continues by itself. | none |
| **NAME needs you to sign in** | The agent's sign-in ended. Every session of that agent shows it. Once you sign in, they carry on without a restart. | **Sign in** |
| **NAME VERSION isn't supported** | The installed agent is a version Octopod can't drive. | **Open in terminal** |
| **This session was interrupted** | Its agent stopped when the Studio restarted. Your next message resumes it. | none |
| **Usage limit reached** | The subscription's limit stopped the turn. Says when it resets. Nothing retries by itself; your next message after the reset works. | none |
| **NAME stopped unexpectedly** | The agent crashed, and has not run since. The conversation is kept. A turn that only failed shows no such banner, and while the agent needs you to sign in, that banner comes instead. | **Resume** |
| **Codex doesn't trust this folder yet** | Codex reads only and asks before every change. To trust the folder, use **Trust this folder in Codex…** in New session (see [Codex and folders it doesn't trust](#codex-and-folders-it-doesnt-trust)), or open the session in a terminal and answer Codex's own question. | **Open in terminal** (⌘T) |
| **MCP server SERVER needs you to sign in** | An MCP server needs a sign-in; its tools are off until then. | **MCP servers** |

## The inspector

The inspector is a column on the right of the conversation. Show or hide it with the inspector button in the session header, with ⌃⌘I, or with **View › Show or Hide Inspector**. It slides open or shut in one smooth motion, and the conversation keeps your place, as with the sessions list. Octopod remembers whether you hid it. On a window under 1,440 points wide it opens over the conversation's right edge instead, above any approval waiting for you and the composer, so their buttons stay in reach; there it stays until you hide it, open another session, or widen the window. Hiding the sessions list or pinning the sidebar never brings the column in or takes it out. Its **×** hides it too. The inspector never takes the keyboard: the composer or the conversation keeps it. With Reduce Motion on, it simply appears or goes.

Its parts fold away with their headers:

- **Agents:** each subagent and background task with its state; for an idle session with work in the background, that the agent continues when it ends, with **Stop** on each task. **Agents view (⌘⇧A)** opens the Agents view.
- **Plan:** while the agent has a plan, how many steps are done and each step.
- **Changes:** the branch and how many files changed, with **Review changes**.
- **Artifacts:** the session's files, with **Preview** and **Download** (**Show in Finder** on the Studio). **All artifacts…** opens the Artifacts sheet.
- **Ports:** the dev servers the session listens on, with **Open** and **Stop**.
- **Context and usage:** how full the context is, the session's cost estimate (list price, not a bill), the agent's subscription meters, and the **Context** and **Usage and limits** panels.
- **MCP servers:** each server's state, with **Sign in** on one that needs it, and the MCP servers panel. **Sign in** opens the MCP servers panel and starts the sign-in there, so you see its page. A server that is **Off in Octopod** has no **Sign in** and doesn't count in "need sign-in".

![The inspector beside the conversation](../../Tests/MCUITests/__Snapshots__/SessionInspectorTests/theSessionAtEachWidth-window.session-1700-light.png)

![The inspector over a narrow session](../../Tests/MCUITests/__Snapshots__/SessionInspectorTests/theInspectorOverANarrowSession.inspector-overlay-light.png)

![Notices above the conversation](../../Tests/MCUITests/__Snapshots__/HandoffSnapshotTests/bannersAboveTheConversation.session-banners-light.png)

## Open in terminal

**Open in terminal** (⌘T, or **…** › **Open in terminal**) hands the conversation to the agent's own terminal app, resumed where it is. Use it for anything only the agent's terminal can do: Codex's folder trust question, or a screen Octopod doesn't offer. MCP servers are added and signed in to without it (see [MCP servers](mcp-servers.md)).

- An idle session opens at once.
- While the agent works, a bar asks **Interrupt and open in a terminal?** first: "The agent is working. Opening the terminal stops its current step; the conversation is kept." Press **Interrupt and open** (or ⌘T again, after a moment: a second press straight away, or a held key, does nothing), or **Cancel** (Escape). The question closes after 5 seconds, or when you switch session.
- From the laptop it asks for Touch ID, for exactly this session and whether it interrupts. Showing the terminal then asks for Touch ID once more, for that terminal: the Studio lets the laptop type into it only with that confirmation. Each time the laptop shows the terminal again (after switching away, say), it asks again.
- Until the Studio has done it, the session stays as it is and ⌘T does nothing more. If the Studio refuses, or doesn't answer in 15 seconds, you can press it again.
- ⌘T does nothing while a sheet (a panel, New session, Review, a sign-in) is open.
- A session that has had no turn yet has no conversation to open: send a message first.
- Opening a terminal needs tmux on the Studio. If tmux can't run, the Studio refuses and the session carries on here; starting and running sessions doesn't need it.
- The Studio stops its own agent first and opens the terminal only once that agent is gone. If it can't be sure the agent is gone, it opens nothing and the session shows as interrupted.

While the conversation is in the terminal, the session shows the terminal live, and the composer's place says **This conversation is open in a terminal**. What you type goes straight to the agent. The mouse wheel scrolls the history, and dragging selects text. The font is set in **Settings › Terminal** (see [Settings](settings.md#terminal)).

**Return to Octopod** (⌘T, or the button) closes the terminal and carries on here. From the laptop it asks for Touch ID only while the agent is still running in the terminal, because the return ends it. If you already quit the agent there, it returns without asking. The button says **Returning…** until the Studio has done it. Quitting the agent in the terminal returns too, within a few seconds. Back from the terminal, the composer has the keyboard. The agent starts again here with your next message, and the conversation then shows what was said in the terminal. If the terminal's agent doesn't close, the session stays in the terminal and you can press **Return to Octopod** again.

![A session open in a terminal](../../Tests/MCUITests/__Snapshots__/HandoffSnapshotTests/terminalStateShowsTheTerminalAndTheReturnBar.handoff-terminal-light.png)

If the terminal can't open, it says **Can’t open this session** and why: tmux isn't installed, the app's key or pinned host key is missing, the session's name isn't safe to pass to tmux, or, on the laptop, the Touch ID confirmation was cancelled. If the Studio refuses the confirmation, the terminal closes with the relay's message.

## Panels

**…** lists the session's panels. Each shows what the agent reports, read-only, and opens at once with what it showed last; "Updating…" shows while the agent is asked again. If the host reports an error for that panel or the agent doesn't answer within 15 seconds, the panel says so ("The host reported an error.", "No answer from the agent.") and keeps what it had. A current Studio says which session and panel an error is about, so an error in another session or panel leaves this one updating. An older Studio doesn't, and then any error ends the wait. While the Studio is unreachable it says "Last updated 3m ago · offline". **Done** or Esc closes it.

- **MCP servers**: each server and its state (**Connected**, **Connecting…**, **Failed**, **Needs sign-in**, **Off**). A server that needs a sign-in has a button. For Codex it is **Sign in**: the panel then shows "Waiting for Codex's sign-in page…", and then the page's host on a line of its own and its address, to copy into a browser. Octopod shows only a plain `https` address; anything else reads "Codex sent a sign-in page Octopod can't show." If no page comes (an error, or nothing in 15 seconds), it says so. The page goes away with the next server list, or once the server is signed in. For Claude it is **Sign in in terminal**, which opens the session in a terminal.
- **Context**, **Usage and limits**, **Permission rules**, **Hooks**, **Memory files** and **Session info**.

![The MCP servers panel](../../Tests/MCUITests/__Snapshots__/PanelSnapshotTests/mcpServersForCodexWithASignInPage.panel-mcp-codex-light.png)

## Rewind and fork

Right-click one of your messages in the conversation:

- **Rewind files to here** first asks the agent what would change. A bar under the message ("Rewind files to “…”?") then says how many files go back and lists them; **Rewind files** does it, **Cancel** (Escape) keeps everything. The conversation stays. It isn't offered while the agent works ("Rewinding waits until the agent finishes its step."). One rewind is asked at a time: until the agent has answered the last one (even one you cancelled or that timed out), or for 2 minutes at most, another says "Waiting for the agent's answer to the last rewind." If the conversation moves on before you answer (a new message, or the agent starts or stops), the question goes: "The conversation moved on: ask again to rewind." Done, it says "Files rewound to that message."
- **Fork from here** starts a new conversation that begins as this one did up to that message. Forking isn't offered from Octopod yet. With Codex the answer is "Fork is not available for Codex yet."; with Claude it says to use **Open in terminal**. From the MacBook a fork asks for Touch ID.
- **Rewind conversation to here** asks first, under the message: "Everything after it is forgotten. The files stay as they are." **Rewind conversation** does it. It isn't offered while the agent works ("Rewinding waits until the agent finishes its step.").

## Background work

When an idle session still runs something in the background, its status says so ("idle · 1 background shell running"), and the inspector's **Agents** part lists each task, with **Stop** to end that task ("Stopped the background task."). The session stays.

## Agents

The **Agents** view lists everything a session runs: the main agent, each subagent it started, and each background task (a shell or an agent). Open it with ⇧⌘A, with **Agents** in the command palette (⌘K), or from **Session › Agents…**. While a subagent or background task runs, the session header says so (**2 agents**); click it to open the view. The inspector's **Agents** part lists them too.

Each row shows the title (the subagent's task, or the command), what it is (**Main agent**, **Subagent**, **Background shell**, **Background agent**), when it started, how long it ran, a subagent's steps, the tokens it used when the agent reports them ("6.0k tokens"), and its state: **Running**, **Waiting on 2 shells**, **Waiting for you**, **Idle**, **Done**, **Failed** or **Stopped**. Times are the Studio's: a background task started when the Studio first heard of it. A Claude subagent run in the background is one row, a **Background agent** with the subagent's steps. Codex calls that only wait for or message a subagent are not listed as subagents. The view lists the last 64 subagents and 64 background tasks of the session.

With an older Octopod on the Studio, rows show no tokens, a background task's start is when this Mac first saw it, and a Claude subagent run in the background can appear twice: as the subagent that launched it (**Done** once launched) and as the background agent.

- ↑ ↓ or `j` `k` move. Return opens the highlighted row:
  - a subagent: the view closes, its steps open in the conversation and the conversation takes the keyboard;
  - a Claude background task: its output appears in a card above the composer. Codex does not report a task's output;
  - the main agent: the conversation goes to its newest message.
- `x` stops the highlighted row. A background task, a Claude subagent run in the background among them, is stopped on its own: the row says **Stop** before you press it, and "Stopping…" until the agent answers. Any other subagent can't be stopped on its own, so `x` interrupts the turn, which stops the subagents with it; its row says **Interrupt turn** before you press it.
- ⌃X then ⌃K asks what it will do, for example "Stop 2 background tasks and interrupt the turn?" or "Interrupt the turn?". Return (or **Stop all**) does it: each background task is stopped, and the turn is interrupted once when a subagent or the main agent runs. Escape (or **Keep running**) takes the question back. For a moment after an interrupt or **Stop all**, `x` and Return do nothing, so a key pressed twice acts once.
- Escape, ⇧⌘A again or a click outside closes the view. The keyboard goes back where it was.

If the agent refuses to stop a task, the row says so in red ("Didn't stop: not running"), and `x` can try again. Pressing Stop again while a stop waits for its answer does nothing. A stop with no answer after 15 seconds, or when the connection drops, shows why on its row ("Didn't stop: No answer from the agent.") and can be tried again.

If an interrupt reaches no running agent, the toast says why: "Couldn't interrupt atelier-a11c: no turn is running".

While the session is open in a terminal, the view still lists everything, but nothing can be stopped from it: it says "Open in a terminal — stop it there." The strip above the composer is hidden.

## End a session

Press **End session**, or ⌘E. It asks **End this session?** ("Press ⌘E again to end"). Press ⌘E again or **End session** within 5 seconds; **Cancel** or switching to another session cancels.

Ending stops the agent and closes the session on the Studio. Its attachments are deleted. A separate worktree is removed if it holds no work, and kept otherwise (see [When the session ends](git-and-review.md#when-the-session-ends)). The conversation stays to read, marked **Ended**.

If Octopod cannot make sure the agent has stopped (it lost contact with it), the session is not ended: it shows **Interrupted**, with the note "Octopod could not make sure the agent stopped, so the session was kept. Try again later.", and keeps its worktree. End it again later.

## Resume a conversation

Every session's conversation is saved by the agent, so you can carry on later in a new session.

- **From an ended session:** the composer is replaced by "Session ended. Its conversation stays here to read. Resume it to carry on where it stopped." Press **Resume**.
- **Any saved conversation:** choose **Session › Resume a Conversation…**, or **Resume** at the top of the New session panel. Pick the project, then the permission mode, then the conversation (its first prompt, agent and age), and press **Resume**.

Resuming from the panel works like starting: with a Codex conversation highlighted, **Allow everything** in a folder Codex doesn't trust shows the same note and offers **Trust this folder in Codex…** and **Use Rules engine instead** (see [Codex and folders it doesn't trust](#codex-and-folders-it-doesnt-trust)). The panel stays open until the Studio answers; when the conversation can't be resumed, it says why and keeps the conversation chosen.

Resuming an ended session with **Resume** keeps that session's own permission mode. From the laptop, resuming an interrupted session that runs in **Accept edits** or **Allow everything** asks for Touch ID ("resume a session that does not ask first"). Resuming from the panel uses the mode shown in its **Permissions** step, which starts at the mode you last picked. From the laptop, resuming in **Accept edits** or **Allow everything** asks for Touch ID.

## Restart a session to apply an update

Running sessions keep the agent build they started with. When a newer Claude Code or Codex is installed, the session header shows **Restart** ("A newer build is installed. Restart to use it — the conversation is kept."). It is available between turns ("session is busy" otherwise). **Session › Restart Session (Apply Update)** and **Restart session** in the composer's agent menu do the same. A restart stops the session's agent and starts it again on the same conversation. If Octopod can't be sure the agent stopped, it starts nothing and answers that the agent was not stopped; the same holds for switching to **Allow everything** and for adding a folder (`/add-dir`). A session whose agent isn't running starts on the newer build by itself the next time you write to it.

## After the Studio restarts

Sessions that were running show **Interrupted by a restart**, and a banner offers to resume them. See [After the Studio restarts](health-and-housekeeping.md#after-the-studio-restarts).

Terminals that an Octopod from before the update started may still run. A banner lists them, and **End** stops one. See [Terminal sessions from before the update](health-and-housekeeping.md#terminal-sessions-from-before-the-update).

When Octopod on the Studio quits, crashes or is updated, sessions keep running: each agent runs under a small helper process that outlives the app. When Octopod starts again, it finds them and picks up where they are.

- A turn that ran on while Octopod was away shows everything it did, in order, once. You get no phone pushes for what happened meanwhile.
- An approval that was waiting is still the same card, waiting for you. Answering it works once.
- If you decided an approval just before Octopod went away and the agent never got the answer, the agent gets it now.
- If the helper process itself stopped, the session shows **Interrupted**, with a note, and keeps the conversation up to that point. **Resume** continues it.
- If Octopod cannot reach a session's agent, or another Octopod is using it, the session shows **Interrupted** with a note saying so, and Octopod starts nothing for it. **Resume** looks again.
- If the helper's folder for a session can't be trusted (it can't be read, or something else owns it), the session shows **Interrupted** with "Octopod cannot trust this session's helper folder (it cannot be read, or something else owns it), so its agent was left as it is. End the session to stop the agent Octopod recorded for it." Octopod starts nothing for it. **End session** stops the agent Octopod recorded when it started, and only that process. If Octopod can't be sure that agent stopped, the session is kept. If Octopod has no record of the agent, the first **End session** says "Octopod can't check this session's helper folder and has no record of its agent. End the session again to set it aside: it ends, and the folder waits for you in Housekeeping." Ending it again sets it aside: the session ends, and its helper folder is kept, listed in Housekeeping as a **Helper folder** that is removed only when you choose to. A session that ends after its recorded agent was stopped leaves its folder there too. Only **End session** does this: restarting a session never sets it aside.
- If the folder that holds all sessions' helpers can't be read, sessions show **Interrupted** with "Octopod cannot read the folder that holds its sessions' helpers, so it can't tell whether this session's agent still runs, and can't end it. Check the folder agents in Octopod's data folder: it must belong to you and be private." **End session** says the same until the folder can be read.
- If Octopod tried to pick a session up again and failed, the note says "Octopod could not re-attach to this session's agent. It was left as it is." Octopod starts no second agent beside it; **Resume** tries again.

After the Studio itself restarts, agents are gone:

- A session whose agent was in the middle of a turn shows **Interrupted**. Its conversation is still there, and ends with a note that says the Studio restarted. Approvals that were waiting are closed; the agent asks again after you resume.
- A session that was waiting for you keeps its status and its conversation. Its agent starts again when you next use the session.

## When an agent stops by itself

- **The agent crashed:** the session shows an error and the banner **NAME stopped unexpectedly**. The conversation is kept and ends with "The agent stopped unexpectedly." When the agent wrote why, its last line follows in quotes after "It last wrote:"; those are the agent's words, not Octopod's. Your phone gets "PROJECT's agent crashed". Press **Resume** to start the agent again on the same conversation.
- **The agent ended:** the session shows **Interrupted**, with a note in the conversation. Press **Resume** to carry on.

In both cases approvals that were waiting are closed.

If the agent crashes three times within a minute, the conversation says so and Octopod stops starting it by itself. **Resume** tries again.

## When the Studio's disk is full

Octopod pauses a session rather than lose any of it. The conversation says "The Studio's disk is full. Sessions are paused.", the banner **The Studio's disk is full** shows, and your phone gets one push for the whole Studio. A message you send meanwhile is refused with the same words. Free some space on the Studio: the session continues by itself, and the conversation says so.

## When the Studio sleeps

While a turn runs, Octopod keeps the Studio awake (Settings › Studio, **Keep the Studio awake while sessions run**). If it sleeps anyway, sessions continue when it wakes: the time asleep counts against no request. The laptop reconnects by itself.

## When the laptop is offline

When the link to the Studio drops, the laptop keeps showing the last state, and after a second a quiet **Reconnecting…** chip at the top of the window. When the laptop has not reached the Studio yet since it started, a banner says **Offline — showing cached state from HH:MM** instead.

While it reconnects, approvals and denials are queued, up to 20. Each shows **Will send when reconnected** with **Don’t send**. A queued verdict is dropped if the decision was answered elsewhere. One that has waited 10 minutes is not sent: its card comes back with "…waited over 10 minutes. Decide again." Messages wait above the composer instead, up to 50, and never expire; see [While the Studio is out of reach](conversation-and-composer.md#while-the-studio-is-out-of-reach). When the Studio is back, verdicts go first, then the messages, in order.

These are not queued: signed approvals, question answers, attachments, renaming, sign-in, model and effort changes, restarts and resuming. Do them once the Studio is back.

After the connection fails for good, the cards say **offline · decisions paused**.

![Offline with a queue](../../Tests/MCUITests/__Snapshots__/OfflineViewTests/offlineBannerWithQueuedChips.offline-banner-queue-light.png)

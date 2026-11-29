# Sessions

> **Being rebuilt.** How sessions run is being rebuilt; see the [structured sessions design](../superpowers/specs/2026-11-29-structured-sessions-design.md). Today each session is the Claude Code or Codex terminal app running in tmux on the Studio, and the session view has a **Terminal** pane that shows it live. This page describes today's behaviour, and this part will change.

A **session** is one Claude Code or Codex conversation working in one project on the Studio. Sessions keep running when you close the window, and when the laptop sleeps or goes offline.

## Start a session

Press ⌘N, **New session** in the window, or **File › New Session**. The New session panel opens with **New** selected.

![New session](../../Tests/MCUITests/__Snapshots__/ViewSnapshotTests/newSessionComposer.new-session-light.png)

Work through the steps in order. Return moves to the next step, every step included; Tab and Shift-Tab move between steps; ⌘Return starts from any step.

1. **Project**: pick it with the arrow keys (or `j` and `k`), or type the start of its name to jump to it. With no projects yet, the panel offers **Add project source…**.
2. **Agent**: Claude or Codex, with ← → or `1`–`2`. This step appears only when both are installed.
3. **Permissions**: **Rules engine**, **Accept edits** or **Allow everything**, with ← → or `1`–`3`. A digit picks the mode and moves on. See [Permission modes](approvals.md#permission-modes).
4. **Name** (optional): type a name, or leave it empty. Return moves on to the prompt; a name Octopod can't use is explained under the field first.
5. **First prompt** (optional): "What should Claude work on? (optional)". Return starts; Shift-Return adds a line.

Press **Start session** (⌘Return), or **Cancel** (Escape). Clicking outside the panel also cancels.

**Options** (click to open) shows the model, the effort and **Separate worktree** (see [Separate worktrees](git-and-review.md#separate-worktrees)). Each starts on **Default**.

A first prompt must not start with "-" and must have at least two words: the chosen agent would read the first as an option and a single word as a command. The message under the prompt names that agent, for example "Write at least two words: Codex reads a single word as a command."

Octopod remembers the last project and the permission mode. The agent, model, effort and worktree start from your defaults in Settings each time (see [Agents and sign-in](agents-and-sign-in.md#defaults-for-new-sessions)).

From the laptop, starting in **Accept edits** or **Allow everything** asks for Touch ID.

## Name a session

A session starts with a generated name (its tmux name). To give it your own:

- click the name in the session header, or press ⌘⇧R, or choose **Session › Rename Session…**;
- type the name; Return or clicking away saves, Escape cancels.

A name is at most 60 characters, on one line. An empty name goes back to the generated one. Renaming needs the connection: offline you get "Not connected: the session keeps its name". An ended session can't be renamed.

![Renaming a session](../../Tests/MCUITests/__Snapshots__/SessionNameSnapshotTests/theHeaderRenameField.session-header-rename-light.png)

## Watch and switch sessions

Pick a session in **Sessions** (⌘2), on Home, on a project page, or in the sidebar.

The session header shows the name, the status, the agent and the permission mode, plus:

- **Conversation** | **Terminal** (⌘T): the two views of the session;
- **…**: **Rename**, **Review changes (N)**, **Ports** and **Artifacts**;
- **End session**;
- in the Terminal view, **Interrupt**.

Switch sessions without the mouse:

- ⌘] and ⌘[: next and previous session in the same project;
- ⌃Tab: the next session that needs you, in any project;
- the chevron beside the name lists the project's other sessions.

The button at the left of the header hides or shows the sessions list.

## Interrupt

**Interrupt** (⌘.) stops the agent's current turn; the session stays. It is on the Now card in the Conversation view and in the header in the Terminal view. Octopod sends the agent an Escape key and shows "Interrupt sent to NAME". The Escape key in Octopod never interrupts.

## The terminal

The **Terminal** view (⌘T) shows the agent's own terminal live. On the Studio it attaches to the session directly; on the laptop it attaches over ssh.

- What you type goes straight to the agent, as if you sat at its terminal.
- The mouse wheel scrolls the history, and dragging selects text. There are no other tmux keys.
- The font is set in **Settings › Terminal** (see [Settings](settings.md#terminal)).

![The terminal view](../../Tests/MCUITests/__Snapshots__/SessionViewSnapshotTests/terminalPane.session-terminal-light.png)

Sometimes the agent shows a screen Octopod doesn't recognise. The conversation then says **This session is waiting in its terminal**: "It shows something only you can answer there. The conversation carries on afterwards." Press **Open terminal** and answer it there. The Inbox also shows a **Needs the terminal** card.

If the terminal can't open, it says **Can’t open this session** and why: tmux isn't installed, the app's key or pinned host key is missing, or the session's name isn't safe to pass to tmux.

## End a session

Press **End session**, or ⌘E. It asks **End this session?** ("Press ⌘E again to end"). Press ⌘E again or **End session** within 5 seconds; **Cancel** or switching to another session cancels.

Ending stops the agent and closes the session on the Studio. Its attachments are deleted. A separate worktree is removed if it holds no work, and kept otherwise (see [When the session ends](git-and-review.md#when-the-session-ends)). The conversation stays to read, marked **Ended**.

## Resume a conversation

Every session's conversation is saved by the agent, so you can carry on later in a new session.

- **From an ended session:** the composer is replaced by "Session ended. Its conversation stays here to read. Resume it to carry on where it stopped." Press **Resume**.
- **Any saved conversation:** choose **Session › Resume a Conversation…**, or **Resume** at the top of the New session panel. Pick the project, then the permission mode, then the conversation (its first prompt, agent and age), and press **Resume**.

Resuming an ended session with **Resume** keeps that session's own permission mode. Resuming from the panel uses the mode shown in its **Permissions** step, which starts at the mode you last picked. From the laptop, resuming in **Accept edits** or **Allow everything** asks for Touch ID.

## Restart a session to apply an update

Running sessions keep the agent build they started with. When a newer Claude Code or Codex is installed, the session header shows **Restart** ("A newer build is installed. Restart to use it — the conversation is kept."). It is available when the session is idle. **Session › Restart Session (Apply Update)** and **Restart session** in the composer's agent menu do the same.

## After the Studio restarts

Sessions that were running show **Interrupted by a restart**, and a banner offers to resume them. See [After the Studio restarts](health-and-housekeeping.md#after-the-studio-restarts).

## When the laptop is offline

When the link to the Studio drops, the laptop keeps showing the last state, with **Offline — showing cached state from HH:MM**.

While it reconnects, approvals, denials and messages are queued, up to 20. Each shows **Will send when reconnected** with **Don’t send**. Queued messages expire after 10 minutes. A queued verdict is dropped if the decision was answered elsewhere.

These are not queued: signed approvals, question answers, attachments, renaming, sign-in, model and effort changes, restarts and resuming. Do them once the Studio is back.

After the connection fails for good, the cards say **offline · decisions paused**.

![Offline with a queue](../../Tests/MCUITests/__Snapshots__/OfflineViewTests/offlineBannerWithQueuedChips.offline-banner-queue-light.png)

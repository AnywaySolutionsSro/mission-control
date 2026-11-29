# The conversation and the composer

> **Being rebuilt.** How sessions run is being rebuilt; see the [structured sessions design](../superpowers/specs/2026-11-29-structured-sessions-design.md). Today Octopod reads the conversation from the agent's own records and types your messages into its terminal. This page describes today's behaviour, and this part will change.

The **Conversation** view (⌘T switches between it and the Terminal) shows the session as a chat: your messages, the agent's replies, the tools it ran, and the approvals and questions waiting on you.

![The conversation view](../../Tests/MCUITests/__Snapshots__/SessionViewSnapshotTests/conversationWithPlanToolsAndApproval.session-conversation-light.png)

## Reading the conversation

- **The Now card** at the top shows what the session is doing: the active plan step or its status, the project, agent, model and how full the context is ("N% context"). See [Plans](questions-and-plans.md#plans).
- **Tool steps.** Each run of commands and file reads folds into one line, such as "Working · 4 steps", "1 failed" or "+12 −4 in 2 files". Click it to show the steps (**Show the steps** / **Hide the steps**). Click a step to see its output or diff, how long it took, and **Copy**. **Settings › General › Tool steps** picks whether they start **Collapsed** or **Expanded**.
- **Background work.** When the agent waits on something running in the background, the card says so, for example "Idle · 1 background shell running · Claude continues when it finishes", with **Show** and **Hide**.
- **Scrolling.** The view follows new messages. When you scroll back, a pill offers "↓ N new" or "↓ Latest". **Show earlier** at the top loads older messages.
- **Copying.** Hover a message for **Copy**. Code blocks have their own **Copy**. Text can be selected.

When the host can't read this agent's conversation, the view says "Conversation view isn't available from this host. The terminal still shows the session." with **Open terminal**.

## Sending a message

Type in the composer (**Ask, steer, or type / for a command**) at the bottom, or press ⌘L to jump to it.

- **Return** sends. **Shift-Return** or **Option-Return** adds a line.
- The agent reads your message after its current step. Until it does, the message shows dimmed: "Queued — Claude will read it after the current step".
- With Claude, **Control-Return** sends now, without waiting for the current step. On a queued message, **Send now** does the same for every queued message.
- A message the agent still hasn't read after 5 minutes shows **May not have been received**, with **Open terminal** to check.

The composer reads **Disconnected** while there is no link, and **Session ended** for an ended session.

![The composer](../../Tests/MCUITests/__Snapshots__/ComposerSnapshotTests/multiLineDraftWithModelAndContext.composer-multiline-light.png)

## Model, effort and agent menus

The chips under the composer open small menus:

- **MODEL**: pick the session's model, or **Default model**. With Claude, switching the model restarts Claude; the conversation is kept. The chip shows **Switching…** until it is done.
- **EFFORT**: pick the reasoning effort, or **Default effort**.
- **AGENT**: **Restart session** ("Runs the newer build; keeps the conversation") and **Sign in again…** ("If the agent says its sign-in ended").

These change this session only, and they are available when the session is idle.

## Attachments

You can attach files and images to a message:

- press the paperclip (**Attach files or images (or paste a screenshot)**);
- paste a screenshot with ⌘V;
- drag files onto the composer or the conversation (**Drop to attach**).

Each attachment shows as a chip, with its upload progress. Remove one with its x.

![Attachments in the composer](../../Tests/MCUITests/__Snapshots__/AttachmentViewTests/composerWithChips.composer-attachments-light.png)

Limits:

- up to 10 attachments per message;
- images up to 30 MB, other files up to 10 MB;
- no folders, no empty files, no unsupported image types;
- nothing that may hold secrets ("May hold secrets, not attached"), such as `.env` files, ssh keys, certificates, key files and databases.

The files are copied to the Studio, into a private folder of the session. Images are converted and their metadata (such as location) removed. The agent gets your message followed by the files' paths on the Studio. A session can hold 200 attachments or 1 GB. Attachments are deleted when the session ends, and after 7 days in any case.

Attachments need the connection. Offline: "Not connected. Send again when the Studio is back". If an upload fails, the chip says "Upload failed. Send to try again".

## Slash commands

Type `/` at the start of the composer to see the agent's commands. Up to six matches show as you type; ↑ and ↓ move, Tab or Return inserts the command, Escape closes the list. Then press Return to send it.

**Claude Code:** `/clear`, `/compact`, `/model`, `/review`, `/context`, `/cost`, `/usage`, `/init`, `/memory`, `/permissions`, `/agents`, `/mcp`, `/hooks`, `/todos`, `/rewind`, `/resume`, `/export`, `/add-dir`, `/security-review`, `/pr-comments`, `/status`, `/config`, `/doctor`, `/help`.

**Codex:** `/new`, `/compact`, `/model`, `/approvals`, `/review`, `/diff`, `/status`, `/init`, `/mention`, `/undo`, `/mcp`, `/quit`.

A command is sent to the agent as text. Some commands open a screen in the agent's terminal (for example `/config` or `/permissions`). Octopod doesn't switch to the terminal for you: press ⌘T to answer it there. If the session stays on such a screen, the conversation shows **This session is waiting in its terminal**.

# The conversation and the composer

> **Being rebuilt.** How sessions run is being rebuilt; see the [structured sessions design](../superpowers/specs/2026-11-29-structured-sessions-design.md). Today Octopod reads the conversation from the agent's own records and types your messages into its terminal. This page describes today's behaviour, and this part will change.

The **Conversation** view shows the session as a chat: your messages, the agent's replies, the tools it ran, and the approvals and questions waiting on you.

![The conversation view](../../Tests/MCUITests/__Snapshots__/SessionViewSnapshotTests/conversationWithPlanToolsAndApproval.session-conversation-light.png)

## Reading the conversation

- **The session header** shows what the session is doing: its status with the active plan step, the agent, the project, the model and how full the context is ("N% context"). The whole plan is in the inspector. See [Plans](questions-and-plans.md#plans).
- **Tool steps.** Each run of commands and file reads folds into one line, such as "Working · 4 steps", "1 failed" or "+12 −4 in 2 files". Click it to show the steps (**Show the steps** / **Hide the steps**). Click a step to see its output or diff, how long it took, and **Copy**. **Settings › General › Tool steps** picks whether they start **Collapsed** or **Expanded**.
- **Background work.** When the agent waits on something running in the background, the card says so, for example "Idle · 1 background shell running · Claude continues when it finishes", with **Show** and **Hide**.
- **Scrolling.** The view follows new messages while you are at the bottom, or within about 40 points of it. When you scroll back, it stays where you are while the reply below keeps growing, and a pill shows **↓ Jump to latest**, with how many new items arrived. It sits on its own band at the bottom of the conversation, just above the composer, so it never covers the text you read. Click it to go back to the newest message. With the conversation selected, End or ⌘↓ do the same, and the pill names those keys; in the composer they keep moving the cursor. Nothing scrolls you down while you read, not even a reconnect that reloads the conversation. A session you left while reading opens again at its newest message. **Show earlier** at the top loads older messages, and what you are reading stays still. A session you have not looked at for 10 minutes, or a very large conversation, keeps only its newest messages loaded. **Show earlier** fetches the rest again from the Studio. Without a connection it says "Earlier messages load when the Studio is connected."
- **Motion.** New messages, cards, banners, the palette and the `/` and `@` lists arrive with a short spring. Switching sessions cross-fades in under a fifth of a second; holding ⌃⇥ switches at once without flicker, and showing or hiding the session list does not fade. Replies never animate as they stream, and keys you type while something opens are kept. With **Reduce motion** on in System Settings › Accessibility › Display, these become short fades or nothing.
- **Streaming on the laptop.** A reply appears as the agent writes it, as on the Studio. Over a slow link it arrives in fewer, larger steps; if a step goes missing, the reply is fetched again and the view shows it whole. Typing, switching to a session you already opened, and the palette never wait for the link.
- **Copying.** Hover a message for **Copy**. Code blocks have their own **Copy**. Text can be selected.
- **Tables.** A Markdown table in a reply shows as a table: a header row, columns aligned as the agent wrote them, and cells that wrap. A table wider than the conversation scrolls sideways in its own frame. A long table shows its first 20 rows and **Show all N rows**. Above the table, **Copy** copies it as Markdown, and **Open** opens the full table view. Text in the table can be selected. Links in a table read as text and do not open.

### The full table view

**Open** shows the whole table in a large sheet over the window:

- Every row and every cell in full. The header stays on top while you scroll.
- Click a column's header to sort by it: ascending, then descending, then back to the original order. Numbers sort as numbers.
- Drag the right edge of a header to make a column wider or narrower.
- **Filter rows** keeps the rows with a cell that contains the text.
- Click a cell to select it and send the keys to the table; ⇧-click selects a block of cells. Return or ↓ in **Filter rows** also moves to the table.
- **Copy** offers **Selection** or **All** as **Markdown**, **CSV** or **TSV**. TSV pastes into Numbers or Excel as cells. **All** copies the header and the rows shown. A cell that starts like a spreadsheet formula (`=`, `+`, `-`, `@`) and is not a number gets a leading `'`, so it never runs as a formula where you paste it.
- A table is kept up to 1,000 rows, 32 columns and 1,000 characters a cell. When rows were left out, the view says how many.
- **Done** or Escape closes it. The keys are under [Keyboard shortcuts](keyboard-shortcuts.md#table-view).
- **Thin centred lines** mark what happened to the session rather than what was said, for example "Interrupted", "Compacted" or "Resumed".
- **Subagent work** shows under the step that started it, indented behind a line. Its steps count in the line above ("Working · 31 steps"). The newest 24 show, and older ones are counted ("7 earlier steps"). Click the count to show them all, and **Show fewer** to fold them again. A very busy subagent keeps its running and newest steps; older finished ones are only counted, failures included.
- **"edited"** on a step means you changed what the tool would run before it ran.
- **Supervisor, under your grant** on a message means you did not type it: the supervisor sent it under a grant you gave (see [Letting the Supervisor run a plan](project-page-and-supervisor.md#letting-the-supervisor-run-a-plan)). **Not typed by you** marks a message a newer Studio says someone else sent.

When the host can't read this agent's conversation, the view says "Conversation view isn't available from this host. The host can't read this agent's conversation." **Open in terminal** (⌘T) still works.

## Sending a message

Type in the composer (**Ask, steer, or type / for a command**) at the bottom. It has the keyboard when you open a session. ⌘L moves the keyboard to it from anywhere; ⌘⇧L moves it to the conversation (for `j` and `k`). A letter typed while the conversation has the keyboard goes into the composer, unless it is one of the conversation's keys. When you leave a field (search, a session's name, a note), the keyboard goes back where it was.

Escape in the composer closes what is open; otherwise it interrupts a working agent; otherwise it does nothing, and the keyboard stays. Escape twice within half a second, with the agent idle and the composer empty, asks to rewind the conversation to your last message: ↑ and ↓ pick an earlier or later message, Return confirms, Escape cancels, and typing closes the question. Tab never leaves the composer.

- **Return** sends, whether or not the agent is working. **Shift-Return**, **Option-Return** or **Control-Return** adds a line.
- Your message appears at the bottom of the conversation the moment you press Return. While the agent works, its new replies appear above your message until the host confirms it; then your message takes its place in the conversation. Until then it is dimmed, with one line saying what became of it. Two exceptions: while the connection is coming back, the message waits above the composer (see [While the Studio is out of reach](#while-the-studio-is-out-of-reach)) and appears when it is sent; and while the conversation is still loading, it appears together with the conversation. The line under it says:

| The line says | What it means | What you can do |
|---|---|---|
| (nothing) | Just sent. | Nothing needed. |
| Sending… | No answer from the host after 2 seconds. | Wait. |
| Not confirmed | No answer after 30 seconds: it may not have arrived. | **Send again**, when the Studio confirms messages (it says so when you connect, or it has confirmed one on this connection). Octopod then sends it under the same name, which the Studio takes only once. A Studio that never confirms messages gets no **Send again** here, because it might type the message twice. |
| Claude reads it after the current step | The agent is holding it for its next step. | **Take back**. |
| Taking back… | Octopod asked the agent to give it back. | Wait. If the agent hasn't used it yet, it goes, and its text is added to the end of what you are typing; where you are typing stays put. If the connection drops first, **Take back** comes back. |
| Delivered into the current step | The agent took it into what it is doing now. | Nothing needed. It joins the conversation shortly. |
| Not delivered: the turn was stopped | You interrupted before the agent read it. | **Send again**. |
| May not have been sent: check the conversation | The Studio could not tell whether the agent got it. | Look at the conversation first. **Send again** only if it isn't there. |

### Earlier prompts and drafts

- **↑** with the cursor on the composer's first line shows the prompt you sent before, in this session. Press it again for older ones. The session's earlier messages from the conversation are there too. Commands you ran and messages sent with attachments are there as you typed them.
- **↓** with the cursor on the last line goes back toward newer prompts. Past the newest, what you were typing before you pressed ↑ comes back.
- In a recalled prompt of several lines, ↑ on its first line and ↓ on its last move through your prompts; on the other lines they move the cursor. A recalled `/command` doesn't open the command list until you type in it. Typing in a recalled prompt makes it your own text: the next ↑ keeps it, and ↓ past the newest prompt brings it back.
- Sending a recalled prompt puts back what you were typing before you pressed ↑.
- While the `@` or `/` list is open, ↑ and ↓ move in the list instead.
- Each session keeps what you typed but didn't send, with the cursor and selection where you left them. Switching to another session and back brings it all back. On the MacBook, unsent text is also kept when you quit Octopod, for up to 32 sessions that are still listed. Hidden or direction-changing characters in it come back as visible marks.

If writing to the agent took too long, or Octopod on the Studio quit, crashed or updated while it was writing the message, the Studio says "The message may not have been sent. Check the conversation before sending it again." The chip reads **May not have been sent: check the conversation**, never **Not delivered**. The message may still arrive: look before you send it again. Its chip offers **Send again**, which sends it as a new message. When the Studio comes back after a restart and finds the message in the agent's own record, it counts the message as delivered, and sending it again from the laptop types nothing twice.

A message whose first word is a command only the palette runs (for example `/mcp`, `/permissions`, `/add-dir`, `/login`) is not sent as text. It is marked **Not delivered**, and a message says "Use the command palette for /mcp". Open the palette with ⌘K and run it there: some of these need Touch ID from the MacBook, and typed as text they would go around that.

**Send again** is hidden while the connection has failed. When the connection has failed, or too many actions are already waiting for it, a message is not taken, and its text (and any attachments) stays where you typed it: in the composer or the review's ask bar.

### Permission mode

- Press **⇧⇥** (Shift-Tab) in the composer, or click the mode chip, to move to the next mode the session offers: for example Rules engine, Accept edits, then Plan, and around again. The chip changes at once. If the host refuses the change, doesn't confirm it within 5 seconds, or the connection drops first, the chip goes back to the session's mode. A refusal says why. Only a refusal of that session's mode change moves the chip back: an error about something else leaves it alone.
- **Allow everything** always asks first. A red bar above the chips asks "Switch to Allow everything?". Choose **Allow everything** to switch, or **Keep current mode** to stay. From the laptop the switch then asks for Touch ID; if you cancel it, the mode stays. Pressing ⇧⇥ again skips it. From the keyboard: Tab moves to the bar, then Return switches and Escape keeps the mode; Tab again goes back to the composer. Return switches only while the composer is empty: with text in it, Return on the bar does nothing, and typing moves the keyboard back to the composer. Escape in the composer also keeps the mode.
- From the MacBook, a change that lets the agent do more without asking (for example Rules engine to Accept edits) asks for Touch ID first. Cancel it and the chip goes back. A change to a stricter mode needs no Touch ID.
- A stricter mode chosen while the agent works applies from its next turn: the turn that runs keeps the mode it started with. The chip reads, for example, **Plan · next turn** until the turn ends.
- Switching Claude into **Allow everything** restarts its agent once, on the same conversation. It waits for the turn to end: during a turn the answer is "Wait for the turn to end first.", and the mode stays. A second change while one is still being applied is refused ("session is busy").
- A session that doesn't report its modes keeps the mode it started with, and ⇧⇥ does nothing.

The composer reads **Disconnected** only when the connection has failed for good (for example **Update Octopod on this Mac**), and **Session ended** for an ended session. While the link is only coming back, you keep typing and sending.

### While the Studio is out of reach

When the laptop loses the Studio (the lid closes, Wi-Fi changes, the network drops):

- Nothing shows for the first second. If the link is still down after that, a small **Reconnecting…** chip appears at the top of the window. It goes away by itself when the Studio is back. If messages are still waiting at that moment, it says **Syncing…** until they have gone. Nothing else moves, and where you are typing and reading stays put.
- You keep typing. Return still sends: the message waits above the composer with **Waiting for the Studio** and a **Cancel** button. **Cancel** puts its text back into the composer.
- When the Studio is back, your waiting messages go in the order you sent them, after any approvals you gave meanwhile. A message you sent just before the link dropped, which the Studio never confirmed, goes again; the Studio takes each message only once, so nothing is typed twice. A Studio that doesn't confirm messages is never sent one twice: that message shows **Not confirmed** instead.
- At most 50 messages can wait. The next one is refused with "Too many messages are waiting for the Studio", and stays in the composer.
- Waiting messages don't expire. A message for a session that ended meanwhile, or that is now open in a terminal, is not sent, and a note says so.
- An approval you confirm with Touch ID is not kept for later: if the link drops while you confirm, Octopod says "Not approved: the connection dropped while you confirmed. Approve again once the Studio is back."
- The conversation catches up with what you missed: no message is lost or shown twice. If you were reading further up, you stay there.

![The composer](../../Tests/MCUITests/__Snapshots__/ComposerSnapshotTests/multiLineDraftWithModelAndContext.composer-multiline-light.png)

## Model, effort and agent menus

The chips under the composer open small menus:

- **MODEL**: pick the session's model, or **Default model**. When the session reports its own models, the menu lists those (and **EFFORT** lists the current model's efforts), and a change applies at once. Otherwise, with Claude, switching the model restarts Claude. Either way the conversation is kept. The chip shows **Switching…** until it is done.
- **EFFORT**: pick the reasoning effort, or **Default effort**.
- **AGENT**: **Restart session** ("Runs the newer build; keeps the conversation") and **Sign in again…** ("If the agent says its sign-in ended").

These change this session only. When the session reports its own models, MODEL and EFFORT work while the agent is working too; otherwise they are available when the session is idle. **Restart session** always waits for the turn to end.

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

The files are copied to the Studio, into a private folder of the session. Images are converted and their metadata (such as location) removed. The agent gets your message followed by the files' paths on the Studio. An image is also handed to the agent as an image, so it sees it and not only its path. A session can hold 200 attachments or 1 GB. Attachments are deleted when the session ends, and after 7 days in any case.

Attachments need the connection. Offline: "Not connected. Send again when the Studio is back". If an upload fails, the chip says "Upload failed. Send to try again".

## Mentions: `@`

Type `@` at the start of a word to name a file, an agent or a skill. A list opens above the composer:

- **Agents** (Claude), or **skills** and **apps** (Codex), show at once, without waiting for the Studio. An app is the agent's own connector, for example a tracker or a drive.
- **Files** of the session's folder come from the agent's own file search, first in the list. When the session's agent isn't running, the Studio looks in the folder itself instead of starting the agent. They appear only once the Studio serves file search for structured sessions; until then the list holds agents and skills only. If you open the list while the Studio is unreachable, it asks for files as soon as the Studio is back. While a search runs, the list says **Searching files…**; after two seconds without an answer, or if the Studio refuses the search, the note goes and the list keeps what it shows.

The list shows up to eight rows at a time and moves with the highlight; under it, a line such as **9–16 of 20** says where you are. ↑ and ↓ move, and **Tab** or **Return** puts the highlighted row into the composer in place of the `@word`. A space follows it, unless a space, tab or line break already does; the cursor goes after it. You can also click a row. **⌘Z** gives back the `@word` you typed.

Escape closes the list; it opens again when you change the text. The list also closes when you send, when you click outside the composer, and when the composer is turned off. While nothing is listed yet, Tab does nothing and Return sends what you typed. Holding Tab or Return acts once.

What goes in is exactly what the row shows: `@path` for a file or folder, `@name` for an agent or an app, `$name` for a Codex skill. An `@` later in a path (`@node_modules/@scope/pkg`) is part of it. Mentions in the composer are tinted. When you send, the message names them for the agent too, as long as each one's text is still there as you inserted it: it may be followed by a space, a line break, or `,` `;` `:` `!` `?` `)` `]` `}` quotes or a full stop that ends the sentence. If you delete or change a mention's text (for example `@a.swift.bak`), it is no longer named, but the text still goes as you typed it.

A file name with hidden characters (for example a right-to-left mark) shows them as `\u{…}` and says **Hidden characters**. It can't be mentioned. Files outside the session's folder are never listed.

### Touch ID for some messages on a laptop

On a laptop, a few messages ask for Touch ID before they are sent. The prompt shows the exact text you are sending. Without the confirmation the message is not sent, a toast says so, and its chip reads **Not sent: it needs Touch ID on this Mac**, with **Send again**. A message sent again after the link came back asks too when it needs it.

- **A mention of a file outside the session's project**, typed by hand: a full path (`@/etc/hosts`), a path in your home folder (`@~/notes.txt`) or one that climbs out (`@../other/file`). The agent may read a mentioned file without asking you first.
- **A mention of a file that may hold secrets**, even inside the project: for example `@.env`, anything in `.ssh`, `.aws` or `.git`, or a key file such as `id_ed25519` or `server.pem`. Only the part of the path inside the project counts: a project in a folder such as `secrets-manager` doesn't make its own files ask. A link inside the project that leads out asks too.
- **A command that changes the agent's settings**, typed as a message: `/config`, `/agents`, `/output-style`, `/import`, `/fast`, `/autocompact` and `/advisor` for Claude, and any command the palette marks as changing your configuration (for example Codex's `/init`).

Mentions of files inside the project, agents and skills need nothing. A new session's first prompt follows the same rule, and its Touch ID also covers the session's mode. So does the text you give `/compact`, `/goal` or a custom `/review`, and a message the Supervisor proposed when you press **Send** on its card. On the Studio itself, nothing asks. A laptop without an approval key can't send these messages; set up access again in **Settings › Security**.

## Commands: `/` and the command palette

The commands come from the session itself: the agent's built-in commands, your own commands and skills, its agents, and what Octopod does natively. A session the Studio drives through its terminal shows a fixed list instead.

**Type `/` at the start of the composer** to see matching commands. Up to six show as you type, and the list says how many more match; ↑ and ↓ move, Tab or Return puts the command into the composer with the cursor after it, and Escape closes the list. Choosing a command never runs it by itself: press Return to send it.

**Press ⌘K for the command palette.** It opens over the session with the cursor in its search field. Type to filter, use ↑ and ↓, and press Return to run the highlighted command, or click one. Right after ⌘K, Return doesn't run a command until you type or move. Escape, a click outside the palette, or ⌘K again closes it, and the keyboard goes back to where you were.

The palette lists:

- **Octopod:** commands Octopod does itself, such as `/model`, `/rename`, `/review` or `/add-dir`. They open a menu, a field or a sheet. `/context`, `/mcp`, `/usage`, `/status`, `/permissions`, `/hooks` and `/memory` open the session's panel. `/rewind` asks to rewind to your last message, and `/fork` forks from the newest message (see [Rewind and fork](sessions.md#rewind-and-fork)). Answers that no panel shows (for example an export's link) appear in a card above the composer; close it with × or Escape.
- **Commands:** the agent's own commands. Choosing one puts it into the composer. Commands marked **Opens a terminal** (for example `/login`) can only be done in the agent's own terminal: choosing one opens the session in a terminal (a working session asks first). Point at the row to see why.
- **Skills** and **Agents:** choosing an agent puts `@name` into the composer.
- **Sessions** and **Projects**, once you type: the other sessions (newest first) and the projects, each marked `›`. Choosing one shows that session, or opens the project's page.

A command marked **Changes your Claude settings** (or Codex settings) writes your agent's configuration. A command marked **Asks for details** opens a small sheet first:

- **Review:** **Uncommitted**, **Branch**, **Commit** or **Instructions**. ← and → (with the field empty) or ⌘1–⌘4 switch between them.
- **Add a folder:** an absolute path.
- **Set the goal:** one line.

Return runs it; if the text can't be used, the sheet says why and stays open.

When you type a command and press Return:

- A command Octopod does itself runs in Octopod and is never sent to the agent as text. For example, `/model opus` switches the model. A session that reports its own models takes the change during a turn too; any other says the model can change once the turn ends, and keeps what you typed.
- If what follows the command can't be used (for example `/add-dir ../x`), the command's sheet opens with it and says why. What you typed stays in the composer until the command runs.
- `/review main` reviews against the branch when `main` is the session's branch or upstream, and `/review a1b2c3d` a commit when it starts one of the session's recent commits. Anything else is review instructions.
- A skill or your own command can't take the name of a command Octopod does itself.
- A command Octopod can't run from the composer (for example `/stop`, which needs a task) stays in the composer with a message.
- Anything else, including your own commands and skills, is sent to the agent as you typed it.

Commands need the connection. Offline, Octopod shows "Not connected: the command was not sent."

From the MacBook, a command that changes what the agent may do or load asks for Touch ID first: rewinding files (not its preview), rewinding the conversation, forking, MCP reconnect, enable or disable, MCP sign-in, reloading plugins or skills, adding a folder and the memory switch. Cancel it and nothing is sent. Reading commands (context, usage, status, rules, hooks, memory, MCP list), export, compact and the others need none.

A command only the agent's own terminal can do answers "This needs the agent's own terminal: use Open in terminal."

**Export** writes the conversation as a Markdown file in the project folder, at `.octopod/exports/<date and time>-<session>.md`, and answers "Exported to .octopod/exports/… in the project folder". A session in a separate worktree exports to the project folder too, not to its worktree, so the export stays when the worktree is removed. The first export also puts a `.gitignore` in `.octopod`, so exports are not committed. Nothing is ever overwritten. If `.octopod` or `.octopod/exports` is a link or a file, the export is refused.

**Add a folder** (`/add-dir`, Claude) gives the session another folder to work in. It works between turns only, and restarts the agent once on the same conversation. The disk's root, the home folder, `/Users`, another user's home folder, `/Volumes`, `/tmp`, the system's folders, your `.claude`, `.codex`, `.ssh` and `Library` folders, and Octopod's own data and upload folders can't be added: "That folder cannot be added." A Studio restart forgets the added folders.

**Mention** in the palette puts `@` into the composer, so the mention list opens.

Escape or × closes an answer card. A link in an answer (for example a sign-in page) is shown as text with **Copy** (⌘⇧C) and **Open** (⌘⇧O). Octopod never opens it by itself, and offers **Open** only for plain web links (not ones with a user name in them).

In a session the Studio drives through its terminal, every command is sent to the agent as text. Some open a screen in the agent's terminal (for example `/config` or `/permissions`). Octopod doesn't open the terminal for you: press ⌘T to open the session in a terminal and answer it there (see [Open in terminal](sessions.md#open-in-terminal)).

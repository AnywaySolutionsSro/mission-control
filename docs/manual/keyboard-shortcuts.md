# Keyboard shortcuts

Press ⌘/ anywhere, or `?` on a list, for the **Keyboard shortcuts** overlay. It lists every shortcut that works where the keyboard is at that moment. ↑, ↓, Page Up and Page Down scroll it. Escape, ⌘/ or a click outside closes it.

Single-letter keys work when no text field has the keyboard. Escape leaves a text field.
⌘N, ⌘F, ⌘0–⌘5 and ⌘/ also work while you are typing in the composer, a reply or the search field. They wait while the New session panel or the lock is in front.

## Anywhere

| Keys | Does |
|---|---|
| ⌘N | New session (in the project on screen, at its first prompt) |
| ⌘0 | Home |
| ⌘1 | Inbox |
| ⌘2 | Sessions |
| ⌘3 | Decided for you |
| ⌘4 | The Supervisor page, with the keyboard in its message field |
| ⌘5 | Dashboard |
| ⌘K | Open or close the command palette |
| ⌘F or `/` | Search sessions and commands |
| ⌘J | Open or close the supervisor panel |
| ⇧⌘J | Turn the supervisor's Doctor mode on or off |
| ⌃⌘G | On the Supervisor page: hide or show the Goals / Memory column (on a narrow window, show it over the thread) |
| ⌃⌘U | On the Supervisor page, on a narrow window: show or hide the suggestions over the thread |
| ⌃⌘I | With a session open: hide or show the inspector (on a narrow window, show it over the conversation). Works from the composer too |
| ⌃⌘. | Revoke every grant you gave the supervisor (while one is live; works even while a text field or a sheet has the keyboard). ⌘K's **Revoke all grants** does the same |
| ⌃Tab / ⌃⇧Tab (or ⌘] / ⌘[) | Next / previous session, in the sidebar's order |
| ⌥⌘1 … ⌥⌘9 | The first to ninth session in the sidebar's order |
| ⌘Return | Go to what needs you: the open session's oldest approval, or the next session that waits |
| ⌘/ | Keyboard shortcuts |
| ⌃⌘S | Keep the sidebar open, or let it collapse |
| ⌃⌘L | Lock Octopod (laptop, while the app lock is on; works even while a text field has the keyboard). The sidebar's lock button and ⌘K's **Lock Octopod** do the same |
| ⌘, | Settings |
| ⌘Z | Undo, while a toast offers **Undo** (a removed project source, a dismissed idea, or a suggestion dismissed by a swipe) and no text field has the keyboard |
| Escape | Close or cancel the front thing (the overlay, the palette, a sheet, search, reply, a rewind question, the project page) |

## Cards (Inbox and Home) and lists

| Keys | Does |
|---|---|
| `j` / ↓ | Next card or session |
| `k` / ↑ | Previous card or session |
| `y` | Approve the selected card (its buttons show the keys) |
| `a` | Approve for this session, only when the card offers it |
| `n`, then Return | Deny: `n` opens the note field, Return sends, with or without a note |
| `r` | Reply: deny with a message |
| `o` or Return | Open the card's session |
| `p` | Open the project page of the selected card or session |
| `?` | Keyboard shortcuts |

After `y`, `a` or `n` decides a card and the selection moves to the next one, those keys wait a little over half a second before they act again.

## Approval card in a session

These work while the card has the keyboard (it shows the focus ring and the keys on its buttons). ⌘Return moves the keyboard to it. Opening a session never does: the composer has the keyboard and the card shows **⌘↩ to review**.

| Keys | Does |
|---|---|
| `y` | Approve |
| `a` | Approve for this session, only when offered |
| `n`, then Return | Deny, with or without a note |
| `r` | Reply: deny with a message |
| Escape | Back to the composer, or to the board when Return on a step brought you here |
| Any other letter | Goes into the composer |

After a decision moves the keyboard to the next waiting card, and when the window comes to the front, `y`, `a` and `n` wait a little over half a second before they act.

`y` alone never approves a plan: it puts the keyboard on the plan's **Approve** button, and Return then approves. `y` and `a` on a form move the keyboard to its first field.

## Question cards

| Keys | Does |
|---|---|
| `1`–`4` | Pick that option |
| Return | Submit |
| Escape | Skip |

## Sessions

| Keys | Does |
|---|---|
| ⌘L | Move the keyboard to the composer |
| ⌘⇧L | Move the keyboard to the conversation |
| ⌘T | Open the session in a terminal; again, return to Octopod. While "Interrupt and open in a terminal?" asks, ⌘T (after a moment) is the yes. Nothing while a sheet is open (a panel, the review, New session, a sign-in, MCP servers, a Git panel or confirmation, the full table view) |
| ⌘. | Interrupt the agent's current turn. Nothing while a sheet is open |
| ⌘E, then ⌘E again | End the session. Nothing while a sheet is open |
| ⌘⇧R | Rename the session. Nothing while a sheet is open |
| ⌘K | Open or close the command palette, with the session's commands first. It doesn't open while a sheet is open |
| ⇧⌘A | Open or close the Agents view |

On the conversation, `j` and `k` move through the turns, `o` or Return opens or folds a tool strip, and End or ⌘↓ goes back to the newest message. Any other letter goes into the composer.

## The composer

| Keys | Does |
|---|---|
| Return | Send, also while the agent works |
| Shift-Return or Option-Return | New line |
| Control-Return | New line |
| Escape | Close what is open (a list, a menu, a question bar). With nothing open, interrupt a working agent. Otherwise nothing: the keyboard stays |
| Escape, Escape | Within half a second, idle and with an empty composer: ask to rewind to your last message. ↑ ↓ pick a message, Return confirms, Escape cancels. Typing closes the question. Holding Escape down counts once |
| ↑ / ↓ | With the caret on the first / last line: the previous / next prompt you sent in this session |
| ⇧Tab | Next permission mode |
| Tab | Accept the highlighted completion. While **Switch to Allow everything?** asks, Tab moves the keyboard to that bar: Return confirms (only with an empty composer), Escape keeps the mode, Tab or typing goes back. Otherwise Tab does nothing; it never leaves the composer |
| → | With the caret at the end: accept the highlighted completion |
| `/` at the start | Show the session's commands; ↑ ↓ move, Tab or Return insert, Escape closes |
| `@` at the start of a word | Mention a file, agent or skill; ↑ ↓ move, Tab or Return insert, Escape closes |
| ↑ on the first line | The previous prompt you sent in this session |
| ↓ on the last line | The next prompt; past the newest, what you were typing |
| ⌘V | Paste text, or a screenshot as an attachment |

## Command palette

| Keys | Does |
|---|---|
| Typing | Find a command, a supervisor row, a session or a project |
| ↑ ↓ | Move through the list |
| Return | Run the highlighted command. Right after ⌘K no row is highlighted (type or move first), except **Start the next step: …** on the Supervisor page or a project page |
| ⌥Return | Ask the supervisor what you typed, with what is on screen. Escape in its message field brings the keyboard back where it was |
| Escape, or a click outside | Close the palette; the keyboard goes back where it was |

In a command's details sheet, Return runs it and Escape cancels. In **Review**, ← → (with the field empty) or ⌘1–⌘4 choose **Uncommitted**, **Branch**, **Commit** or **Instructions**.

On a command's answer card: Escape closes it, ⌘⇧C copies a link, ⌘⇧O opens it.

## Agents view

| Keys | Does |
|---|---|
| ↑ ↓ or `j` `k` | Move through the rows |
| Return | Open the highlighted row: a subagent's steps in the conversation, a Claude task's output, or the newest message for the main agent. While "Stop every subagent and background task?" asks: stop them all |
| `x` | Stop the highlighted background task, or interrupt the turn for a subagent or the main agent |
| ⌃X, then ⌃K | Ask to stop every subagent and background task (within 1.5 seconds); the question says what will stop |
| Escape, or a click outside | Take back the "Stop all?" question; otherwise close the view, the keyboard goes back where it was |

## MCP servers

In the MCP servers sheet (see [MCP servers](mcp-servers.md)):

| Keys | Does |
|---|---|
| ↓ ↑ or `j` `k` | Move through the servers |
| `n` | Add a server |
| `e` | Edit the server |
| ⌫ | Remove the server (shows the command first) |
| `s` | Sign the server in |
| `u` | Turn the server off in Octopod, or back on (Claude) |
| `r` | Read the list again |
| `a` | The other agent's servers |
| ⌘↩ | In the form: show the command. In the confirmation: run it |
| Escape | Back, or close |

## Table view

In the full table view (a table's **Open** in the conversation):

| Keys | Does |
|---|---|
| ↑ ↓ ← → | Move between cells |
| ⇧↑ ⇧↓ ⇧← ⇧→ | Extend the selection |
| ⌘A | Select every cell |
| ⌘C | Copy the selection as TSV (with nothing selected, the whole table) |
| ⌘F | Filter the rows |
| Return | Sort by the selected cell's column; again for descending, then off |
| Escape | Close |

## New session panel

| Keys | Does |
|---|---|
| ↑ ↓ (or `j` `k`) | Choose a project or conversation |
| Typing | Jump to a project by name |
| ← → or `1`–`3` | Choose the agent or permission mode (a digit also moves on) |
| Return | Next step, in order; starts from First prompt, resumes from Conversation |
| Shift-Return | New line in the first prompt |
| Tab / Shift-Tab | Next / previous step |
| ⌘Return | Start session, or Resume |
| Escape | Cancel |

## Suggestions

These work after you click a row of a **Suggestions** list (see [Suggestions](suggestions.md)).

| Keys | Does |
|---|---|
| `j` / ↓ | Next row |
| `k` / ↑ | Previous row |
| Return | The row's button; on **Update…**, the first Return shows the command and the second runs it |
| `d` or ⌫ | Dismiss |
| `s` | Snooze for a day |
| `S` | Snooze for a week |
| Escape | Put a shown command away, then leave the list |

The shortcut overlay lists these while a **Suggestions** list has the keyboard. On a trackpad, a two-finger swipe right on a row does what Return does, and a swipe left dismisses it with **Undo** (see [Swiping a row](suggestions.md#swiping-a-row)).

## Goals board

These work after you click a goal or a step on a project page's **Goals** board (see [Goals and plans](project-page-and-supervisor.md#goals-and-plans)).

| Keys | Does |
|---|---|
| `j` / ↓ | Next goal or step |
| `k` / ↑ | Previous goal or step |
| Return | On a step: its brief's card, when one is open; otherwise ask the supervisor for one ("Write the brief for step 4"). On a step with a session: open the session |
| `n` | New goal |
| `e` | Edit the goal's title. Return saves, Escape cancels |
| `x` | Mark the step (or the goal) done; again, back to do |
| `f` | Follow the goal, or stop following it |
| ⌫ | Remove the goal (on a goal's row; **Undo** in the message that follows) |
| ⌥↑ / ⌥↓ | Move the selected goal up / down |
| ← / → | Fold / unfold the selected goal's steps |
| Escape | Leave the board |

## Memory

On the Supervisor page's **Memory** tab, after a click on a note:

| Keys | Does |
|---|---|
| `j` / ↓, `k` / ↑ | Next / previous note |
| Return | Confirm a note marked **check**; on any other note, edit it |
| `e` | Edit the note |
| ⌫ | Delete the note (with **Undo**) |
| Escape | Leave the list |

While a note is edited, Return saves it and Escape keeps it as it was.

## Supervisor cards

A card never takes the keyboard by itself. In the Thread's composer or the supervisor panel's:

| Keys | Does |
|---|---|
| ⌥↑ | Move the keyboard to the newest card; again, to the one before |
| ⌥↓ | The next card; past the newest, back to the composer. These work from a card too |
| Escape | While the supervisor answers your message: stop it; the keyboard stays in the composer. It never stops a summary, ideas, a briefing or a followed goal's check. Otherwise as before (the panel closes; the Thread hands the keyboard back) |

On the card the keyboard is on (its border turns blue and its buttons show their keys):

| Keys | Does |
|---|---|
| Return | Its main button: **Save plan**, **Start session**, **Start selected (n)**, **Retire note** or **Replace note**, **Save note**. Nothing while the button is disabled (a long text not yet opened with **Show all**) |
| `x` | Dismiss it |
| Escape | Back to the composer |

So accepting the newest proposal takes two keys (⌥↑, Return), and dismissing it two (⌥↑, `x`).

On the start sheet of a proposed session (**Edit before starting…**):

| Keys | Does |
|---|---|
| ⌘Return | Start the session as shown |
| Escape | Close without starting |

The shortcut overlay (⌘/) lists the board's and the cards' keys while a project page or the supervisor panel is open.

## Start picker (ideas and proposals)

| Keys | Does |
|---|---|
| `s` | Open the start picker on an idea |
| `1` / `2` / `3` / `4` | Start in Rules engine / Accept edits / Plan / Allow everything |
| Escape | Close without starting |

## Review changes

| Keys | Does |
|---|---|
| `j` / `k` | Next / previous file |
| `n` / `p` | Next / previous hunk |
| ⌘F | Find in the open file |
| Escape | Close the innermost thing: search, ask bar, file, review |

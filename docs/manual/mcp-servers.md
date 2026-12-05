# MCP servers

MCP servers give an agent more tools: a program it starts, or a service it reaches at an
address. Octopod lists, adds, edits and removes them, and signs you in to them, without a
terminal.

Octopod changes a server only by running Claude Code's or Codex's own command for it
(`claude mcp …`, `codex mcp …`), and only after you saw that command and pressed **Run**.

## Where to find them

- **A project's servers.** On the project page, **MCP servers** in the header. The sheet
  shows the project's servers and your own, for Claude or Codex.
- **Your own servers.** **Settings** › **Agents**, **MCP servers…** on Claude's or Codex's
  card. These reach every project's sessions.
- **From a session.** `/mcp` opens the session's **MCP servers** panel: the servers its agent
  has connected now. **Manage servers…** there opens the project's sheet.

The sheet needs a connection to the Studio and a Studio whose Octopod is new enough. If it
is older, the button says "The Studio’s Octopod is too old to manage MCP servers. Update it."

## The list

![The MCP servers sheet](../../Tests/MCUITests/__Snapshots__/McpSheetSnapshotTests/theListShowsEachServersScopeStateAndActions.mcp-sheet-list-light.png)

Each row shows:

- the server's name and where it is kept:
  - **This project, you**: this project, for you only (Claude's `local`);
  - **Project (.mcp.json)**: the project's `.mcp.json`, shared with everyone who checks the
    project out;
  - **Yours**: every project of yours;
  - **Managed elsewhere**: set by your organisation, a plugin or claude.ai. Octopod shows it
    but cannot change it;
- its state: **Connected**, **Needs sign-in**, **Failed**, **Connecting…**, **Off**, or
  **Not checked** (Codex does not connect to list its servers; a running session says how it
  is);
- the program it runs, or its address;
- what went wrong, when the agent said.

Values of environment variables and headers are never shown, here or anywhere in Octopod.

**Refresh** (r) reads the list again. Claude checks each server while it lists them, so a
long list takes a moment.

## Adding and editing

**Add server** (n) opens the form. **Edit** (e) opens it with the server's settings.

- **Name**: letters, numbers, `-` and `_` (Codex also takes `:`, `@`, `/` and `.`), up to 64,
  not starting with `-`.
- **Kept**: where the server is kept (see above). Codex keeps every server in your own
  settings. Your own servers (from Settings) can only be kept as **Yours**.
- **Kind**: **Program**, **HTTP address** or **SSE address** (Claude only).
- A program: the **Program**, its **Arguments** one per line, and **Environment** variables.
- An address: the **Address** (http or https, without a user name or password) and, for
  Claude, **Headers** such as `Authorization`. Headers go only to an https address or to
  this Mac (`localhost`). Codex takes no headers: it signs in with **Sign in**, or reads a
  token from a **Token variable** of your environment; only the variable's name is written.
- Values are typed into hidden fields. When you edit a server, a variable or header you
  leave empty keeps its current value ("Unchanged").
- Programs, arguments and addresses are not treated as secrets: put tokens in a variable or
  a header.
- For Codex, a program server's variables go to Codex on its command line: "Codex receives
  these values on its command line, which other local users can read while it runs."
- When you edit a Claude program server, its arguments are flagged "Read back from text:
  check spaces and quoting." Claude prints them joined by spaces, so an argument with a
  space in it shows as two. Fix them, or press **They are right**; until then **Show the
  command** stays off.
- A server whose program, arguments or address were too long or unusual to read back has
  no **Edit**: Octopod can't write it back as it is. You can still remove it.
- The form says what is wrong before you can go on, for example "Use a name of letters,
  numbers, - and _ (up to 64), not starting with -."

**Show the command** (⌘↩) asks the Studio what it will run. Nothing changes yet.

## Removing

**Remove** (⌫) asks the Studio for the command too.

## The confirmation

![The confirmation of a change](../../Tests/MCUITests/__Snapshots__/McpSheetSnapshotTests/theConfirmationShowsTheExactCommandsMasked.mcp-sheet-confirm-light.png)

You see the exact commands, in order, the folder they run in on the Studio, and for Claude
what is given on the command's input. Every variable and header is named, with its value
shown as `•••`, the ones an edit keeps included; the Studio passes them as you typed them,
or as they were. An edit also shows the server **Before** and **After**. If any part of the
commands can't be shown in full, the confirmation says so and **Run** stays off.

- **Run** (⌘↩) runs it. From the laptop it asks for Touch ID first, for exactly these
  commands. If you cancel Touch ID, nothing runs and the confirmation stays.
- **Cancel** (Escape) goes back, and the Studio forgets the preview. Closing the sheet does
  the same. Cancel works while the change runs too.
- If the link to the Studio drops while a change runs, or you press Cancel then, the sheet
  goes back to the list and says "The Studio didn’t answer. The change may or may not have
  been made: press Refresh to read the list again." Press **Refresh** to see where things
  stand.
- A confirmation works once, within five minutes. After that: "That preview has expired.
  Preview the change again."

Afterwards the sheet says what happened, for example "Added files. New sessions use it;
restart a running session to use it there.", or what the agent's command said when it
refused. An edit that keeps the name and place removes the server and adds it again. If
adding it fails, Octopod puts the old server back and says so: "Adding web again failed
(…). The old server was put back as the agent showed it." If that fails too: "Removed web;
adding it again failed (…): enter its values again." Before an edit runs, the Studio reads
the server again; if it can't, nothing changes and the sheet says so. If the agent's command
doesn't finish in time, the change may or may not have been made: the sheet says so, and
**Refresh** shows where things stand.

## New and running sessions

New sessions use the servers as listed. A session that is already running keeps the
servers it started with: to give it a change, end it and resume its conversation in a new
session (see [Sessions](sessions.md)). Turning a server off in Octopod is the exception: it
reaches running sessions at once (see below).

## Signing in

A server with **Needs sign-in** has **Sign in** (s). It works through a running session of
that agent in the project (for your own servers, in any project), because the session's
agent waits for the sign-in's answer:

- the page's address shows under the server, with its site on a line of its own;
- **Open in browser** opens it in the browser of the Mac you are on. Nothing opens before
  you click;
- on the laptop, Octopod first forwards the one port of the Studio the agent waits on. A
  page that would send your browser to any other port is not shown: "The agent sent a
  sign-in page Octopod can't show.";
- finish signing in in the browser; the state turns **Connected** by itself. **Open again**
  opens the page again.

If no session can sign in, **Sign in** is greyed out: "Start a Claude session in this
project to sign in." (or Codex). The session's own **MCP servers** panel has the same
**Sign in**, and shows the page with **Open in browser**.

With a Studio whose Octopod is older, a Claude session's **Sign in in terminal** opens the
session in a terminal instead.

## Turning a server off in Octopod

Some servers can't be removed from Octopod: claude.ai connectors, plugins, and servers your
organisation manages (**Managed elsewhere**). You can still turn any Claude server off for
Octopod's sessions, so it never asks you to sign in there.

![Use in Octopod in the sheet](../../Tests/MCUITests/__Snapshots__/McpOffSnapshotTests/theSheetShowsEachServersSwitchAndAConnectorTurnedOff.mcp-sheet-use-light.png)

- Every row of Claude's list has a **Use in Octopod** switch, **Managed elsewhere** ones
  included. Turn it off (or press u on the row) and the server shows dimmed, as **Off in
  Octopod**, with no **Sign in**.
- Every Claude session in Octopod then turns the server off: new sessions as they start,
  running ones at once. Turning the switch back on turns it back on in running sessions too.
- Octopod writes none of Claude's files. It uses Claude Code's own per-session switch for
  the server, the one `/mcp` uses. It is not yet confirmed whether Claude Code also remembers
  that switch for the project, so a terminal session there may find the server off too.
  The server stays in claude.ai.
- The choice is kept on the Studio, so it is the same on the Studio and the laptop. From the
  laptop the switch asks for Touch ID first.
- Codex's list has no switch: Codex can turn a server off only in its own settings.
- The switch needs a Studio whose Octopod is new enough; with an older one there is none.

A session's **MCP servers** panel shows the servers turned off in Octopod dimmed, as **Off in
Octopod**.

### "MCP servers need you to sign in"

![The banner with Don't ask for these](../../Tests/MCUITests/__Snapshots__/McpOffSnapshotTests/theBannerOffersDontAskForThese.mcp-banner-dont-ask-light.png)

Servers turned off in Octopod never count toward this banner. The banner of a Claude session
also has **Don't ask for these**: it turns every server the banner names off in Octopod in one
step (after Touch ID on the laptop). They leave the banner at once and a message says, for
example, "Turned off 2 MCP servers in Octopod", with **Undo** (or ⌘Z). Undo brings them back
and changes nothing. To turn one back on later, use its switch in the sheet.

### claude.ai connectors

A server whose name starts with "claude.ai" is a connector you added in claude.ai. Its row
says "Remove it for good in claude.ai › Settings › Connectors"; **Open claude.ai** opens that
page in your browser. Nothing opens until you click it.

## Keys

In the sheet's list: j/k or ↓/↑ move, n adds, e edits, ⌫ removes, s signs in, u turns the
server off in Octopod or back on (Claude), r reads the list again, a shows the other agent's
servers, Escape goes back or closes. In the form and
the confirmation, ⌘↩ goes on and Escape goes back. See
[Keyboard shortcuts](keyboard-shortcuts.md#mcp-servers).

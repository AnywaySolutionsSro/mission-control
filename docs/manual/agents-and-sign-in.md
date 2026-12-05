# Agents and sign-in

> **Being rebuilt.** How sessions run, and how the agents sign in, is being rebuilt; see the [structured sessions design](../superpowers/specs/2026-11-29-structured-sessions-design.md). This page describes today's behaviour, and this part will change.

Octopod drives two coding agents on the Studio: **Claude** (Claude Code) and **Codex**. They are installed and signed in on the Studio. **Settings › Agents** shows them, on the Studio and on the laptop: "The coding agents on the host: sign-in, updates, and what new sessions start with."

![Settings › Agents](../../Tests/MCUITests/__Snapshots__/LifecycleSnapshotTests/settingsAgents.settings-agents-light.png)

Each agent's card shows:

- whether it is installed: **Installed · vX**, **Not installed**, **Installed, not answering**, or why Octopod can't use it, for example "Octopod supports Codex 0.172; this Mac has 0.180.0". A Codex Octopod doesn't support can't start or resume a session: New session says the same;
- its sign-in: **Signed in**, **Signed in · ends in 3d**, **Sign-in ended**, **Signed out** or **Sign-in unknown**;
- whether an update is available;
- for Codex, two notes: "Octopod supports Codex 0.172.x; another version opens in a terminal only", and "Trust questions are answered in a terminal".

If the list is empty ("Waiting for the host to list its agents."), press **Refresh**.

## Sign an agent in

Press **Sign in…** on the agent's card (it is red when the agent is signed out). You can do this on the laptop too. No code is typed into Octopod, and nothing of the sign-in is stored on the laptop.

**Claude** signs in in a terminal on the Studio. The sheet says "Sign in to Claude in a terminal on the Studio."

1. Press **Open sign-in in terminal**. On the laptop, confirm it with Touch ID first ("open Claude sign-in on the Studio"): the terminal types into the Studio's own sign-in. The Studio runs Claude's own sign-in (`claude auth login`, with your Claude subscription) in a terminal window named `login-claude`, and the sheet shows that terminal. On the laptop it comes through the app's connection, like a session's terminal (the laptop's line needs **Live terminal view**), and showing it asks for Touch ID once more, for that terminal. It needs tmux on the Studio.
2. In the terminal: open the page it shows, sign in, and paste the code the page shows back into the terminal.
3. "This sheet updates when Claude reports it is signed in." Octopod types nothing into the terminal and reads nothing from it; it asks Claude whether it is signed in. If the terminal's sign-in ends signed out, or nothing happens for 16 minutes, the sheet says the sign-in failed.

Pressing it again while the terminal is open shows the same sign-in; it is not started over. When the button is greyed out, the sheet says why: "Connect to the Studio first.", or "The Studio’s Octopod is too old to open it. Update it, or run claude auth login in a terminal on the Studio." Octopod never offers Claude's API-billing sign-in (`--console`).

**Codex** signs in in a browser. On the laptop, confirm it with Touch ID first ("sign Codex in on the Studio"): the sign-in replaces the account every Codex session on the Studio uses. If you cancel, the sheet closes. The sheet says "The sign-in runs on the Studio. Finish it in a browser here; nothing is stored on this Mac."

1. **Open the sign-in page**: press **Open in browser** (or **Copy link**). The link is the ChatGPT sign-in page that Codex on the Studio gives Octopod. Octopod shows it only when it is on `auth.openai.com`. It is valid for 10 minutes ("Link expires in 9:05").
2. **Sign in on the page.** "Sign in on the page. Codex on the Studio finishes the sign-in, and this sheet updates." No code is typed.

With a Studio that runs an older Octopod, Codex signs in with a device code instead: the sheet shows the link and **Enter this code on the page**, with the code, **Copy** and how long it stays valid.

The page sends your browser back to `localhost` on the Studio. On the laptop, **Open in browser** first forwards that port from the laptop to the Studio, and the sheet adds "Port 1455 is forwarded to the Studio until then." The forward ends when you close the sheet. If the port can't be forwarded, the sheet says so, for example: "Couldn’t forward port 1455 to the Studio. Port 1455 is in use on this Mac. Quit what uses it, then try again. You can sign in on the Studio instead, in Settings › Agents." **Copy link** copies the page without forwarding anything.

When it works: "AGENT is signed in. Its sessions pick it up on their own." Press **Done**. If it fails, the sheet says why, with **Try again**.


### When a session's sign-in ends

When one session's agent says its sign-in ended, every session of that agent shows it. A session whose agent was signed out shows a red banner, "AGENT needs you to sign in": "Its sign-in ended. Sign in again from here; the session picks it up." Press **Sign in**. **Sign in again…** in the composer's agent menu does the same. The Inbox shows a **Login required** card with **Log In…**.

Signing in again never loses the conversation.

## MCP servers

Signing in to an MCP server, and adding or removing one, is on its own page: [MCP servers](mcp-servers.md).

## Sign-in pages inside a session

Some things a session does open a sign-in page of their own, for example an MCP server that needs you to log in. The conversation then shows a card, **Sign-in page from SITE**, with **Sign in** and **Not now**.

- On the Studio, the page opens in the Studio's browser.
- On the laptop, it opens in the laptop's browser. Octopod forwards the page's return port to the Studio until you are signed in, for 10 minutes at most: "Opens in the browser on this Mac, not on the Studio."

After **Sign in**: "Finish signing in in the browser. This card updates when the session gets the answer." Then **Signed in.** If you don't finish in time: "Not finished within 10 minutes, so the forward was closed." If the port is taken on the laptop: "Port N is in use on this Mac. Quit what uses it, then try again."

## Update an agent

**Update** on an agent's card updates it on the Studio. On the laptop, confirm it with Touch ID first ("update the agent on the Studio"); if you cancel, nothing is sent and **Update** can be pressed again.

- Claude: "Claude updates itself; this restarts idle sessions on the new build." Only sessions whose agent is running are restarted, each between turns; the message says how many, and how many wait for their turn to end.
- Codex: "Updates Codex on the host, then resumes its idle sessions." It runs only while no Codex session is working, then restarts each running Codex agent ("Codex 0.172.4; restarted 1 running session(s)."). A session whose agent isn't running starts on the new version the next time you write to it.

The card shows **Updating…**, then **Updated** or **Update failed**. Busy sessions keep the old build until you restart them (see [Restart a session to apply an update](sessions.md#restart-a-session-to-apply-an-update)).

## Defaults for new sessions

The **New sessions** card sets what New session starts with:

- **Default agent**: "Preselected in New session when both are installed." **Host default** leaves it to the Studio.
- Each agent's **Model** and **Effort**, or **Default**.

You can change both for one session in New session's **Options**, and later in the composer's menus.

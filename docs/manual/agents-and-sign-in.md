# Agents and sign-in

> **Being rebuilt.** How sessions run, and how the agents sign in, is being rebuilt; see the [structured sessions design](../superpowers/specs/2026-11-29-structured-sessions-design.md). This page describes today's behaviour, and this part will change.

Octopod drives two coding agents on the Studio: **Claude** (Claude Code) and **Codex**. They are installed and signed in on the Studio. **Settings › Agents** shows them, on the Studio and on the laptop: "The coding agents on the host: sign-in, updates, and what new sessions start with."

![Settings › Agents](../../Tests/MCUITests/__Snapshots__/LifecycleSnapshotTests/settingsAgents.settings-agents-light.png)

Each agent's card shows:

- whether it is installed: **Installed · vX**, **Not installed**, or **Installed, not answering**;
- its sign-in: **Signed in**, **Signed in · ends in 3d**, **Sign-in ended**, **Signed out** or **Sign-in unknown**;
- whether an update is available;
- for Codex, two notes: "Octopod supports Codex 0.172.x; another version opens in a terminal only", and "Trust questions are answered in a terminal".

If the list is empty ("Waiting for the host to list its agents."), press **Refresh**.

## Sign an agent in

Press **Sign in…** on the agent's card (it is red when the agent is signed out). You can do this on the laptop too: "The sign-in runs on the host. Finish it in a browser here; nothing is stored on this Mac."

**Claude:**

1. The Studio starts Claude's own sign-in (`claude auth login`, with your Claude subscription) in a terminal window named `login-claude` on the Studio. Octopod shows no link for it and types nothing into it.
2. Sign in in that window: open the page it shows, sign in, and paste the code the page shows back into the window.
3. Octopod checks Claude's sign-in from outside the window. As soon as Claude reports it is signed in, or the window's sign-in ends, the sheet says so.

Octopod never offers Claude's API-billing sign-in (`--console`).

**Claude, in a terminal:** the Studio can run Claude's own sign-in (`claude auth login`, with your Claude subscription) in a terminal window named `login-claude`, where you can see it and type. It is shown like a session's terminal, on the Studio and on the laptop (the laptop's line needs **Live terminal view**). Sign in there: open the page it shows, sign in, and paste the code the page shows back into the window. Octopod types nothing into the window and reads nothing from it. Opening it again while it is open shows the same sign-in; it is not started over. It needs tmux on the Studio.

**Codex:**

1. **Open the sign-in page**: press **Open in browser** (or **Copy link**). The link is the ChatGPT sign-in page that Codex gives Octopod; it is valid for 10 minutes.
2. Sign in on the page. Codex tells Octopod when you are done; no code is typed.

When it works: "AGENT is signed in. Its sessions pick it up on their own." Press **Done**. If it fails, the sheet says why, with **Try again**.

Octopod shows only secure (https) sign-in links.

### When a session's sign-in ends

A session whose agent was signed out shows a red banner, "AGENT needs you to sign in": "Its sign-in ended. Sign in again from here; the session picks it up." Press **Sign in**. **Sign in again…** in the composer's agent menu does the same. The Inbox shows a **Login required** card with **Log In…**.

Signing in again never loses the conversation.

## Sign-in pages inside a session

Some things a session does open a sign-in page of their own, for example an MCP server that needs you to log in. The conversation then shows a card, **Sign-in page from SITE**, with **Sign in** and **Not now**.

- On the Studio, the page opens in the Studio's browser.
- On the laptop, it opens in the laptop's browser. Octopod forwards the page's return port to the Studio until you are signed in, for 10 minutes at most: "Opens in the browser on this Mac, not on the Studio."

After **Sign in**: "Finish signing in in the browser. This card updates when the session gets the answer." Then **Signed in.** If you don't finish in time: "Not finished within 10 minutes, so the forward was closed." If the port is taken on the laptop: "Port N is in use on this Mac. Quit what uses it, then try again."

## Update an agent

**Update** on an agent's card updates it on the Studio.

- Claude: "Claude updates itself; this restarts idle sessions on the new build."
- Codex: "Updates Codex on the host, then resumes its idle sessions."

The card shows **Updating…**, then **Updated** or **Update failed**. Busy sessions keep the old build until you restart them (see [Restart a session to apply an update](sessions.md#restart-a-session-to-apply-an-update)).

## Defaults for new sessions

The **New sessions** card sets what New session starts with:

- **Default agent**: "Preselected in New session when both are installed." **Host default** leaves it to the Studio.
- Each agent's **Model** and **Effort**, or **Default**.

You can change both for one session in New session's **Options**, and later in the composer's menus.

# Backlog

Ideas the owner wants built later. They are not part of any current plan and nothing here is scheduled. Each one gets a spec in `docs/superpowers/specs/` and a plan in `docs/superpowers/plans/` before work starts.

## Supervisor acts on both machines

Added 2026-11-30.

- The supervisor can act on the Studio (the host) and on the laptop (the remote machine that connects to it), not only on the Studio.
- Owner decisions (2026-11-30):
  - The supervisor can act on the laptop, not only read there.
  - Every action on the laptop needs Touch ID on the laptop.
  - The user sees one supervisor in one interface. It monitors and acts on both machines and on the projects of both.
  - Work on the laptop counts against the same supervisor budget.
  - A proposal for the laptop made while the laptop is asleep or offline waits until the laptop is back, however long that takes, until the owner acts on it or dismisses it. The Studio never runs it instead.
  - While the Studio is on, the Studio runs the supervisor (model calls, memory, scheduled work). The laptop runs it only while the Studio is off, then hands memory and spending back.
- Still open (technical, for the spec): which tools run where, and how the laptop exposes them.

## Projects on both machines

Added 2026-11-30.

- Octopod works on the Studio's projects (as now) and also on the laptop's own local projects.
- Local projects run their sessions on the laptop with the laptop's own subscription (Claude Code and Codex signed in there). Subscriptions only, no API keys.
- Owner decisions (2026-11-30):
  - The laptop works on its own projects while the Studio is shut down.
  - One list of projects and sessions, each clearly marked as on the Studio (remote) or on the laptop (local).
  - No moving sessions or worktrees between machines for now; there is no use case yet.
  - Usage meters show both machines, one row each (e.g. "Claude · Studio" and "Claude · Laptop"), even when both use the same subscription.
  - The laptop gets housekeeping for itself (updates, disk, leftovers), shown in the same Suggestions list and marked by machine.
  - A project cloned on both machines is two separate entries ("atelierhlavina · Studio" and "atelierhlavina · Laptop"), each with its own sessions, notes, goals and ideas.
  - With the Studio shut down, the supervisor still works for laptop projects: it can run from the laptop, and its memory and budget sync when the Studio is back.

## Bug: a message sent while a turn runs can go unanswered

Added 2026-11-30. Reported by the owner; not investigated or fixed yet.

- **Seen:** in a Claude session, the agent was running a long shell step (a `gh` command). The owner sent "Was it now merged?". The composer bubble showed **Delivered into the current step**, but the question was never answered, neither during the step nor after it ended.
- **Expected:** a message typed during a turn is answered: either the agent replies to it within the turn, or the turn ends and the question is taken as the next turn.
- **What "Delivered into the current step" means today:** Octopod handed the text to Claude Code during the running turn, mid-turn steering (`docs/manual/conversation-and-composer.md`, the table of composer states; `Sources/MCUI/Views/Session/PendingInputBubble.swift`).
- **Possible causes, to check:**
  - Claude Code takes a steering message as extra context and doesn't treat it as a question that needs an answer.
  - The text reaches the model only at the next tool boundary, so a single long step delays it, and the turn may end without the model addressing it.
  - Octopod marks it delivered before Claude Code has really accepted it.
- **Ideas for the fix:**
  - Show the steering message in the conversation where the agent saw it.
  - When the turn ends and the agent hasn't addressed it, offer **Ask again** or send it as the next turn automatically.
  - Let a question sent while the agent works wait for the next turn by default, so steering is a deliberate choice.

## Bug: MCP Sign in stays greyed out for a server added after the sessions started

Added 2026-11-30. Reported by the owner; not fixed yet.

- **Seen:** the owner added `atelier-admin-prod` (Claude, **This project, you**) while a Claude session in the project was running. In the **MCP servers** sheet the row shows **Needs sign-in** with **Sign in** greyed out, and the tooltip says "Start a Claude session in this project to sign in.", although a Claude session is running there.
- **Why:** `HostEngine.withLiveState` (`Sources/MCHost/Engine/HostEngine+Mcp.swift`) offers a session for sign-in only when the server is in that session's own MCP list (`compose.mcp`). That list comes from the session's catalog when it starts (`HostEngine+Catalog.swift`). A session started before the server was added never lists it.
- **Proposed fix (agreed shape, not scheduled), about 1 to 2 hours with review:**
  - **Say what is going on.** When no running session lists the server, the row says "The running Claude sessions started before this server was added" and names them, instead of "Start a Claude session in this project to sign in."
  - **Fresh lists after a change.** After a change in the sheet, Octopod asks each running session of that agent in the project for its MCP list again (Claude's `mcp_status`), so the rows are current.
  - **Restart and sign in, one click.** **Sign in** becomes **Restart "<session>" and sign in**. Octopod stops that session's Claude Code and starts it again with `--resume <session id>`, in the same project, worktree and settings (Octopod already resumes conversations this way). The conversation goes on, and the new process reads the current MCP list at start. Octopod then starts the sign-in through it (`mcp_authenticate`), and the sign-in page shows as usual.
  - **Safeguards:**
    - offered only while the session is idle; during a turn the button says to wait or to interrupt first;
    - never while an approval or question is open, so nothing is dropped;
    - the button says what will happen first;
    - from a laptop it needs Touch ID, like any session control.
  - **Not relied on:** Claude Code's `mcp_reconnect` request reconnects a server in a running session, but whether it can load a server added after the session started is unknown. The repo has no evidence and agents may not run the real `claude`. If a live check shows it works, the button can use it and skip the restart; otherwise the restart alone fixes it.
  - **Tests:** a server added while a session runs; the row's text and button; restart then sign-in on a fake agent; refused while busy, with an approval open, or without presence.
- **Related:** a server that refuses Claude Code's `localhost` sign-in callback (such as the production admin, which allows it only in `local` and `testing`) fails after the browser step. The sheet could say so when the sign-in ends in an error, and point to the claude.ai connector.

## Bug: a new Codex session with Allow everything fails as "could not start session" in a folder Codex doesn't trust

Added 2026-11-30. Reported by the owner; not fixed yet.

- **Seen:** New session in `followme` (`~/cad/followme`), agent Codex v0.172.0, permissions **Allow everything**, name "FollowMe POC", first prompt "Update artifacts on the desktop". **Start session** shows only the toast "could not start session". The toast's **Resume** opens the Resume tab with the project's older Codex conversations, not the session the owner tried to start.
- **Cause, from the host log:** `handshake failed: Codex does not trust this folder` (`host.log`, 2026-11-30 12:50 and 13:01 UTC). `CodexSession.handshake` (`Sources/MCHost/Agents/Codex/AppServer/CodexSession+Handshake.swift`) refuses **Allow everything** (bypass) in a folder Codex hasn't marked trusted (`untrustedFolder`). That refusal is deliberate: Octopod never answers Codex's trust question for the user. Earlier Codex sessions in `followme` were started by the old terminal engine, where the trust question was answered by hand, or before the trust entry changed.
- **Today's workaround:** pick **Rules engine** or **Plan**, which start in an untrusted folder read-only or with approvals. Or trust the folder in Codex itself: run `codex` in `~/cad/followme` in a terminal and accept its trust question. Then **Allow everything** works.
- **What's wrong in Octopod:**
  - **The error isn't shown:** the toast says only "could not start session"; the real reason is in the host log only.
  - **The sheet doesn't warn:** **New session** lets you pick **Allow everything** for a folder where Codex will refuse it.
  - **Resume is misleading:** the session never started, so there is nothing of it to resume. Resume shows other conversations.
  - **The first prompt is lost:** the typed prompt and name are gone after the failure.
- **Fix ideas:**
  - Show the host's reason in the toast and in the sheet: "Codex doesn't trust ~/cad/followme, so it refuses Allow everything there."
  - Give the fix in the sheet: **Start with Rules engine instead**, and **Trust this folder in Codex…**, which opens `codex` in a terminal on the Studio in that folder so the owner answers the trust question themselves. Octopod never answers it.
  - In **New session**, check the folder's trust when the agent and folder are picked (the app-server already reports it: `folderIsTrusted`), and mark **Allow everything** as unavailable with the reason before **Start session**.
  - Keep the sheet open with the name and first prompt after a failed start, instead of closing it and offering **Resume**.
  - Test it: an untrusted folder with each permission mode; the error text; the sheet keeping the draft.

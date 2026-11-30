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

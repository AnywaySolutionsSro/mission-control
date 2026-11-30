# Backlog

Ideas the owner wants built later. They are not part of any current plan and nothing here is scheduled. Each one gets a spec in `docs/superpowers/specs/` and a plan in `docs/superpowers/plans/` before work starts.

## Supervisor acts on both machines

Added 2026-11-30.

- The supervisor can act on the Studio (the host) and on the laptop (the remote machine that connects to it), not only on the Studio.
- Open questions for the spec: which tools run where, how the laptop exposes them to the Studio's supervisor, and how consent (clicks, grants, Touch ID) works for actions on the laptop.

## Projects on both machines

Added 2026-11-30.

- Octopod works on the Studio's projects (as now) and also on the laptop's own local projects.
- Local projects run their sessions on the laptop with the laptop's own subscription (Claude Code and Codex signed in there). Subscriptions only, no API keys.
- Open questions for the spec: a local host engine on the laptop, or a second, local role; how the window shows projects and sessions from two machines; where usage, housekeeping and the supervisor live for local work; and how this works when the Studio isn't reachable.

# Session engine: structured sessions

> **Being built.** This engine is not in `Sources/` yet. This page will describe it once the code lands.

Octopod is moving from a terminal UI in tmux to each agent's structured protocol:

- Claude Code through `claude -p` with stream-json on stdin and stdout;
- Codex through one `codex app-server` per session, JSON-RPC over stdio.

Until the code is merged, the sources of truth are:

- the design: [docs/superpowers/specs/2026-11-29-structured-sessions-design.md](../superpowers/specs/2026-11-29-structured-sessions-design.md);
- the plan: [docs/superpowers/plans/2026-11-29-structured-sessions.md](../superpowers/plans/2026-11-29-structured-sessions.md);
- the spikes: [docs/research/2026-11-28-structured-sessions/](../research/2026-11-28-structured-sessions/).

The engine that runs today is described in [session-engine-tmux.md](session-engine-tmux.md).

## Updating this page

Each change that lands a part of the new engine documents that part here, in the same commit. Describe only what the code does. The design stays in the spec.

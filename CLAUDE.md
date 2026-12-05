# Octopod: working agreement

## Documentation is part of every change

The repository keeps two sets of Markdown documentation. They must always describe the code as it is.

- **`docs/technical/`** is for people and agents who change Octopod:
  - architecture, targets and modules, data flow, the wire protocol, the agent drivers, storage, security model, testing, build, release, and operations.
  - Start at `docs/technical/README.md`.
- **`docs/manual/`** is for people who use Octopod:
  - installing, connecting the laptop to the Studio, working with sessions, approvals, the supervisor, projects, git and review, settings, keyboard shortcuts, and troubleshooting.
  - Start at `docs/manual/README.md`.

### Rules

- A change that adds, removes or alters behaviour updates the affected pages **in the same commit**: technical pages for how it works, manual pages for what the user sees and does.
- A change with nothing to document says so in its report or PR description.
- A new feature isn't done until both sets cover it. Reviewers check this and treat stale or missing docs as an Important finding.
- **Describe, don't speculate.** Document what the code does. Planned work belongs in `docs/superpowers/plans/`, not in the docs. Where a page covers an area that is being rebuilt, it says so at the top, with a link to the spec.
- **Plain style:**
  - short sentences, present tense;
  - real names of types, files, messages and settings, with `Sources/...` paths in technical pages;
  - no marketing language.
  - The manual uses the app's own labels and never needs the source code.
- **Never document secrets:** no tokens, keys, account details or the user's private paths.

## Other docs

- `docs/superpowers/specs/` holds designs and `docs/superpowers/plans/` holds implementation plans.
- `docs/research/` holds spikes.
- These are historical records. The two documentation sets above are the current truth.
- `README.md`, `SECURITY.md` and `docs/RELEASING.md` stay. The documentation sets link to them rather than repeating them.

## Quality bar

- **Gate:** `scripts/check.sh` must pass, with 100% coverage.
- **Security first:**
  - Tests never touch real user data, `~/.claude`, `~/.codex`, or the `-L mission-control` tmux server.
  - Octopod never changes the user's global agent configs (`~/.claude/settings.json`, `~/.claude.json`, `~/.codex/config.toml` and the like) on its own. The shipped app changes them only in the cases below, each one only after the user's click, with the exact change shown first:
    - **The Doctor's config-change card (S18):** the app edits `~/.claude/settings.json` or `~/.codex/config.toml` itself and keeps a backup.
    - **MCP servers (MCP1):** the app adds, edits, removes and signs in to MCP servers only through the agents' own commands (`claude mcp …`, `codex mcp …`, Claude's `mcp_authenticate`). Those commands write the agents' configs; Octopod never writes those files itself. From a laptop, Touch ID confirms the exact command.
    - **Codex folder trust (CDX1):** **Trust this folder in Codex** asks Codex itself to record that it trusts a project folder (Codex writes its own `projects."<folder>".trust_level`). Octopod never writes that file itself and never answers a trust question on its own. From a laptop, Touch ID confirms the exact folder.
  - When the app runs an agent's CLI for the user (a session, a sign-in, a usage Refresh), the CLI may update its own state files, as it does when run by hand. That is the agent's own behaviour, not Octopod editing its configs.
  - Development, tests and agents never touch any of these files and never run the real `claude` or `codex`, not even with `--help`. Learn CLI shapes from fixtures and docs; anything that needs a live run goes to `docs/notes/live-checks.md` for the owner.
- **Commits:** local only. Commits are `<type>: <description>`. Nothing is pushed without the owner's go-ahead.

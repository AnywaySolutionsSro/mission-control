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
  - Nothing ever modifies the user's global agent configs.
  - Exception, for building the Supervisor doctor's config-change card (task S18) only: the shipped app may edit `~/.claude/settings.json` or `~/.codex/config.toml` after the user clicks the card. The card shows the exact change first and keeps a backup. Development, tests and agents still never touch these files.
- **Commits:** local only. Commits are `<type>: <description>`. Nothing is pushed without the owner's go-ahead.

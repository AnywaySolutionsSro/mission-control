# Octopod technical documentation

This set is for people and agents who change Octopod. It describes the code as it is.

- The manual for people who use Octopod is in [../manual/README.md](../manual/README.md).
- The rules for keeping both sets current are in [CLAUDE.md](../../CLAUDE.md).

## What Octopod is

Octopod is a native macOS app, built with SwiftUI as one SwiftPM package in Swift 6. It runs AI coding agents (Claude Code and Codex) on one Mac, the Studio, and lets the user answer their permission requests from the app. The app runs on the Studio itself and on a laptop that reaches the Studio over ssh.

Start with [architecture.md](architecture.md).

## Pages

### The whole system

| Page | Covers |
|---|---|
| [architecture.md](architecture.md) | The Studio host inside the app, the laptop client, roles, ssh and Tailscale, `mc-relay`, a permission request end to end |
| [targets.md](targets.md) | Every SwiftPM target: purpose, main types with paths, dependencies |
| [wire-protocol.md](wire-protocol.md) | `ClientMessage` and `ServerMessage`, the line codec and its limits, events, snapshots, sequence numbers, versions |
| [security.md](security.md) | Where each control lives and the invariants to keep. Links to [SECURITY.md](../../SECURITY.md) |

### The host

| Page | Covers |
|---|---|
| [host-engine.md](host-engine.md) | `HostEngine`: its state, entry points, every extension and its responsibility, the maintenance loop |
| [store.md](store.md) | The host folder, the SQLite store, tables, audit triggers, retention, migrations, configuration files |
| [rules-and-decisions.md](rules-and-decisions.md) | The rules engine, the policy, permission modes, the decision flow, questions, trust questions (answered in a terminal only), the client's plan, form and scoped approval cards |
| [session-engine-tmux.md](session-engine-tmux.md) | What tmux still does beside the structured engine: hand-offs, sign-in windows, terminals from before the update, the lockdown; sessions without a drive; what the old engine left in the data folder |
| [session-engine-structured.md](session-engine-structured.md) | The replacement engine. **Being built**: driver contracts, transport, live timeline, fixtures, the approval broker, the Claude driver with its commands, catalog and history, the Codex wire layer so far, and pointers to the spec |
| [session-broker.md](session-broker.md) | The durable per-session broker. **Being built**: the journal, the host–broker wire, paths, `meta.json`, the replay contract, the broker process, and the host's side (`BrokerTransport`, the launcher, the scanner) |
| [client-structured-sessions.md](client-structured-sessions.md) | The client's side of structured sessions: sending into a running turn, pending chips, the session catalog, ⇧⇥ modes, the command palette and `/` completion, the `@` mention picker, notices and nested tool calls, the terminal hand-off, banners, panels, rewind and fork |
| [agents-and-lifecycle.md](agents-and-lifecycle.md) | Agent inventory, models and efforts, restart, resume, sign-in, agent updates |
| [remote-link.md](remote-link.md) | The laptop's link under the messages: flow control, priority lanes, liveness and reconnects, ssh options and masters, chunk sizes, measured thresholds |
| [resilience.md](resilience.md) | Start order, restart causes, interrupted sessions, keep-awake, relaunch after a crash, readiness, logging |

### Features

| Page | Covers |
|---|---|
| [git-and-review.md](git-and-review.md) | How the host runs git, the Git panel, writing actions, session worktrees, the review |
| [supervisor.md](supervisor.md) | Run kinds, models, caps, the budget, the API key, every tool, proposals, the global thread |
| [artifacts-attachments-ports.md](artifacts-attachments-ports.md) | Artifacts and downloads, composer attachments, port scanning and forwarding, sign-in links |
| [health-and-housekeeping.md](health-and-housekeeping.md) | The health sample, subscription usage, housekeeping, project sources, project logos |
| [mcp-servers.md](mcp-servers.md) | Listing, adding, editing and removing MCP servers through the agents' own CLIs, previews and their tokens, signing a server in through its session |
| [presence-and-phone.md](presence-and-phone.md) | Presence proofs, new devices, ntfy pushes, phone approvals, macOS notifications, the app lock |
| [updates.md](updates.md) | Sparkle at run time: the policy check, the pinned feed, updating a host with pending decisions |

### Working on the code

| Page | Covers |
|---|---|
| [testing.md](testing.md) | `scripts/check.sh`, the coverage gate, test targets, safety rules, the fake runners, snapshots, e2e, CI |
| [build-and-release.md](build-and-release.md) | SwiftPM, `scripts/`, the bundle, versions, CI workflows. Links to [docs/RELEASING.md](../RELEASING.md) |

## Where to look for a task

| Task | Start at |
|---|---|
| Add or change a message | [wire-protocol.md](wire-protocol.md), then `Sources/MCProtocol/Messages.swift` and `Sources/MCHost/Engine/HostEngine+Messages.swift` |
| Change what runs without asking | [rules-and-decisions.md](rules-and-decisions.md), then `Sources/MCCore/Policy.swift` |
| Add a table or a column | [store.md](store.md#migrations), then `Sources/MCHost/Store/Migrations.swift` |
| Add a supervisor tool | [supervisor.md](supervisor.md#tools), then `Sources/MCHost/Supervisor/Tools/` |
| Change how sessions run | [session-engine-structured.md](session-engine-structured.md) and the structured-sessions spec |
| Change what the laptop's key may do | [architecture.md](architecture.md#mc-relay), then `Sources/MCRelayKit/` and `Sources/MCAccess/AuthorizedKeyLine.swift` |
| Add a view | [targets.md](targets.md#mcui), then [testing.md](testing.md#snapshot-tests) |
| Cut a release | [docs/RELEASING.md](../RELEASING.md) |

## Other documents

These stay where they are. The pages above link to them instead of repeating them.

| Document | What it is |
|---|---|
| [README.md](../../README.md) | Install and setup for users |
| [SECURITY.md](../../SECURITY.md) | The security policy |
| [docs/RELEASING.md](../RELEASING.md) | How releases are built, signed and published |
| `docs/superpowers/specs/`, `docs/superpowers/plans/` | Designs and implementation plans. Historical records |
| `docs/research/` | Spikes. Historical records |

The two documentation sets are the current truth. Specs, plans and research say what was intended at the time they were written.

## Conventions of this set

- One page per area.
- Short sentences in the present tense.
- Real names of types, files, messages and settings, with `Sources/...` paths.
- Each page describes what the code does. It does not describe plans.
- A page about an area that is being rebuilt says so at its top and links the spec.
- No secrets and no private paths.

A change that adds, removes or alters behaviour updates the affected pages in the same commit.

# Mission Control — Design

**Date:** 2026-11-27
**Status:** Draft for approval
**Reviews:** builder check (Opus), architecture review (Fable 5.2). Findings folded in. [V] = verified against official docs during review.

## 1. Intent

An engineer runs up to ~20 AI coding sessions (Claude Code, Codex) in parallel across many projects on one powerful Mac (a Mac Studio). The bottleneck is no longer the coding. It is:

- knowing **which session is waiting on me**,
- getting **the context needed to decide** without re-reading a terminal scrollback,
- doing all of that **from another machine** (a laptop), without opening and closing terminal windows.

Mission Control is the user's **own agent harness** for that machine. It owns all agent sessions, sees all projects and the local environment, and runs a **supervisor Claude agent** that the user works with. The supervisor triages, decides technical matters on its own, prepares business decisions with a recommendation, gives second opinions, and can start or continue work on request. The Mac app on the laptop is a window into it. **The Studio does all the work.**

It must be a general tool that friends can install and run for their own projects on their own machines.

**Delivery style:** a proof of concept installable on the laptop as soon as possible, then improved iteratively as issues appear in real use. No multi-day big-bang build. See §10.

## 2. Goals

1. One list of **decisions that need me**, across all projects and sessions, each with enough context to answer it in under a minute in most cases.
2. The supervisor **decides without me whenever no business logic is in question**, and logs every such decision with reasoning.
3. **Control every session remotely**: start, answer, nudge, interrupt, restart, retire, and view live output.
4. **Talk to the supervisor** about any project or session ("what needs me?", "why is X stuck?", "start a session in Y and do Z", "second opinion on this plan").
5. Notifications: native macOS notifications on the laptop, plus **free phone push via ntfy** so being away from the laptop doesn't freeze everything.
6. **No hosting.** Nothing the user has to run or pay for outside their own machines.
7. Installable by friends with a single app download and a short setup.
8. **100% test coverage** (see §11).
9. **Security is a prime requirement** for every solution and implementation choice (see §11a).
10. **Everything is reviewed** before it lands (see §11a).
11. **It must look sick: modern, cool, sleek, responsive, fast** (see §6a).

## 3. Non-goals

- No cloud service, relay, or account system. (GitHub Releases is used only to distribute signed updates.)
- No phone app. The phone only receives push notifications (and later, perhaps, ntfy action buttons).
- No team/multi-user collaboration on one machine: one person per host.
- Not a replacement for the terminal; the user can always attach to any session.
- Mission Control is not itself a coding agent for project work; it orchestrates Claude Code / Codex sessions.
- macOS only.

## 4. Anti-goals (failure even if it "works")

- The decision list is noisy: the user ends up reviewing technical trivia.
- The supervisor quietly makes a business-logic call the user would have made differently, and the user can't see or undo it.
- Sessions stall for hours because the laptop was closed.
- The tool opens a remote shell to the machine (open ports, weak auth), or the supervisor can be prompt-injected into approving dangerous actions.
- Decision cards are so thin the user still has to open the terminal to understand them.

## 5. Architecture

```
 Laptop                                     Mac Studio (does all the work)
┌──────────────────────────┐  SSH         ┌──────────────────────────────────────────┐
│ Mission Control.app      │ ◄──────────► │ Mission Control.app — HOST role          │
│ CLIENT role (SwiftUI)    │ (LAN or      │ (menu bar, launched at login)            │
│  inbox, decision cards,  │  Tailscale)  │  ├─ Session manager (tmux)               │
│  sessions, supervisor    │              │  ├─ Hook intake (bundled mc-hook CLI →   │
│  chat, native terminal   │              │  │   Unix socket)                        │
│  (SwiftTerm over ssh →   │              │  ├─ Rules engine (deterministic)         │
│  tmux attach), native    │              │  ├─ Triage + supervisor (Claude API      │
│  notifications           │              │  │   via URLSession)                     │
└──────────────────────────┘              │  ├─ Decision store (SQLite)              │
        Phone ◄── ntfy push ──────────────│  ├─ ntfy push                            │
                                          │  └─ Control API (Unix socket, 0600)      │
                                          │  tmux: claude / codex worker sessions    │
                                          └──────────────────────────────────────────┘
```

### 5.1 Components

- **One native Swift app, two roles** (user's choice: no web service, no web view).
  - **Host role** (Studio): a menu-bar app launched at login (`SMAppService` login item), with the engine running in-process. It owns sessions, hook intake, rules, triage, the supervisor, the database, ntfy and the control API. It also has a local window, so a single-Mac user can use it as host and client at once.
  - **Client role** (laptop): a fully native SwiftUI interface (§6).
- **`mc-hook`**: a tiny CLI bundled inside the app. Claude/Codex run it as a command hook, and it relays the payload to the host's Unix socket and blocks for the answer. This uses a command hook rather than an `http` hook, so no TCP listener is needed.
- **Claude API** is called directly over HTTPS (Messages API, tool use) from Swift. The Agent SDK is not needed: triage is a single structured call, and the supervisor's tools are implemented in Swift.
- **Code organisation:** a thin app target over Swift packages (`MCCore` for the domain, rules and decisions; `MCHost` for tmux, hooks, the store and the supervisor; `MCClient` for transport and view models; `MCProtocol` for shared message types). All behaviour lives in the packages.

### 5.2 Connectivity and security

- The host's control API listens on a **Unix socket** (mode 0600) only. No TCP port.
- The client reaches it over SSH using the user's existing keys (Remote Login on the host), by Unix-socket forwarding or by running a bundled relay over the SSH channel (builder's call). Reachability away from home comes from Tailscale (free tier) or any VPN.
- **Live terminal:** the client's native terminal view (SwiftTerm) runs `ssh -t <host> tmux -L mission-control attach -t <session>`. It is a real terminal: type, scroll, interrupt.
- Every server→client event carries a **sequence number**. On reconnect (laptop sleep drops the tunnel constantly) the client replays from its last cursor.
- The app ships Developer ID-signed, non-sandboxed (needed to spawn `ssh`/`tmux` and read `~/.ssh`). For the POC, a locally built, ad-hoc-signed build installed by a one-command script is fine.

### 5.3 Session manager

- Worker sessions run in Mission Control's own tmux server (`tmux -L mission-control`), one tmux session per worker, named `<project>-<shortid>`.
- Starting a session means choosing project dir, agent (claude, later codex), initial prompt, and model. Hook configuration is injected **per session** (`claude --settings <generated file>`); the user's global config is never modified.
- Operations: start, send text, interrupt (Esc), restart, resume (`claude --resume`), retire, live view (`capture-pane` stream), and attach from a terminal on the host.
- **Later:** each session in its own git worktree by default; a git snapshot ref per turn (enables real undo); a concurrency cap for builds/tests across sessions; adoption of sessions in the user's own tmux.
- State per session: project, agent, status (`working`, `waiting-on-supervisor`, `waiting-on-me`, `idle`, `done`, `errored`), current task, last activity.

### 5.4 Event intake

| Source | Mechanism | Used for |
|---|---|---|
| Claude Code permission prompts | **`PermissionRequest`** hook [V] (fires only when a prompt would appear, so the user's own allow rules filter first). Runs the bundled `mc-hook` command, which relays to the host's Unix socket. **Holds** until decided and returns allow/deny + message. | Rules / supervisor / user decision |
| Claude Code needs input | `Notification` hook with matchers `idle_prompt`, `agent_needs_input`, `elicitation_dialog` [V] | "Session waiting on me" |
| Claude Code turn end / failure | `Stop` (input includes `last_assistant_message` [V]) and `StopFailure` | Status, triage, turn-end review. `Stop` can block = continue [V]; respect `stop_hook_active` and the 8-continuation cap [V]. |
| Codex | Codex hooks [V]: `PermissionRequest`, `PreToolUse`, `Stop`, `SessionStart` (600 s default timeout). Same intake path as Claude. `codex app-server` [V] later. | Same as Claude |
| Transcripts | JSONL under `~/.claude/projects` / `~/.codex/sessions`, **secondary** context only (format unstable); prefer hook payloads | Context for cards |

**Holding a pending decision:**
- The hook holds while the decision is pending (configurable timeout, default 24 h). The session shows `waiting-on-me`.
- Pending decisions are persisted by `tool_use_id`. If the host engine restarts, the hook reconnects and retries.
- **To verify early (POC):** what Claude Code does when a `PermissionRequest` hook times out. The intended fallback is the normal interactive prompt; it is unconfirmed.

### 5.5 Deciding: rules, triage, supervisor

Decisions flow through three stages:

1. **Hard rules (deterministic code, no model).**
   - **Always escalate to the user**, and the model can never approve these: irreversible or outward-facing actions. Examples are force-push, push to protected or shared branches, PR/merge, production deploys, data deletion, migrations against real databases, sending emails or messages, and spending money. Matching uses command and tool patterns, plus per-project config.
   - **Always allow:** reads, edits inside the session's project dir, and allowlisted build/test commands. These are logged as "rule: <name>".
2. **Triage (model, tool-less).** Anything the rules don't settle goes to a small structured-output Claude call with no tools: `{decide: allow|deny|escalate, business_logic: bool, reason, summary, recommendation}`.
   - Calls for independent events run in parallel.
   - The triage model sees untrusted text (transcripts, diffs), so it has **no tools**. That limits what a prompt injection can achieve to a wrong classification within the hard-rule fence.
3. **Supervisor (model with tools, chat).** The conversational agent the user talks to. It can list sessions, get context, start, steer or interrupt sessions, and run investigation commands through a **command allowlist** (read-only enforcement in code, not by prompt). It cannot approve actions in the hard-rule "always escalate" set.

**What counts as business logic** (escalated): product behaviour, pricing and money flows, data model or retention, user-facing copy, roles and permissions, scope changes, and ambiguous requirements. When uncertain, escalate. Everything technical is decided automatically and appears in the **"Decided for you"** feed with reasoning.

**Catching business logic changed silently (three layers):**
1. Workers get injected instructions to stop and ask when they touch business logic (cheap first net).
2. **Turn-end review:** at `Stop`, the host computes the git diff since the last reviewed snapshot itself, so Bash/sed/codegen edits are covered. A fresh-context reviewer, with no worker narrative, checks it.
   - It runs only when the diff touches per-project sensitive paths (migrations, pricing, permissions, copy, schema) or exceeds a size threshold.
   - It runs async, and a business-logic finding becomes a decision card (confirm or roll back).
3. **Hard gate at the irreversible boundary:** commit to a shared branch, push, PR, or merge is held until the diff has been cleared.

**Per-project policy:** a note per project defining what counts as business logic there, sensitive paths, and always-ask/always-allow rules. A global default ships with the app.

**Learning from corrections:** "should have asked me" (or the reverse) on any auto-decision makes the supervisor propose a rule. The user confirms it; rules are never added silently.

**Second opinion:** on any card or session, the supervisor reviews the plan or diff independently of the worker.

**Credentials [V]:**
- The supervisor and triage use an **Anthropic API key**, the permitted path for a distributed app built on the Claude API / Agent SDK. Max plans include monthly API credits that may cover it.
- The host never reads, stores, or proxies Claude subscription OAuth tokens.
- Workers stay ordinary `claude` sessions on each person's own login, which is explicitly permitted.
- **Personal mode:** for the owner only, the supervisor may instead run as an ordinary `claude` session with Mission Control MCP tools on their subscription. It is not the default for friends.

### 5.6 Decision store

SQLite on the host. Main entities: `projects`, `sessions`, `events` (with sequence numbers), `decisions` (pending/answered/expired, decided by rule/triage/supervisor/user, reasoning), `policies`, `policy_rules`, `supervisor_conversations`. All history is local and exportable.

### 5.7 Notifications

- **Laptop:** native macOS notifications from the app.
- **Phone:** ntfy push.
  - The POC uses the free public ntfy.sh server with a random secret topic, sending **only a headline** ("atelier needs you: approve migration"). No code, diffs, or transcripts.
  - Later, optionally self-host ntfy on the Studio over Tailscale (free, no third party).
- Notification rules: which decisions notify, quiet hours (later).

## 6. The app (UI)

1. **Inbox: decisions waiting on me.** Sorted by how long a session has been blocked. Badge count.
2. **Decision card:**
   - a one-line headline
   - why it needs the user
   - context: original task, relevant recent conversation, diff or proposed command, test state
   - options plus a recommendation and reasoning
   - actions: approve / deny / reply in free text / ask supervisor / second opinion / open live view
3. **Agent provider always visible (user requirement):** every session listed in the left sidebar (grouped under its project) shows a provider indicator — Claude or Codex — next to its name; the same badge appears on session tiles, cards and the live view header.
4. **Sessions board:** sessions grouped by project with status, last activity, current task. Start a new session. Click into a **live view** with a send-text box and interrupt.
4. **Decided for you:** feed of auto-decisions with reasoning, "should have asked me", and undo where possible.
5. **Supervisor chat.**
6. **Projects:** list, policy notes, defaults.
7. **Settings:** host/pairing, ntfy topic, API key status.

## 6a. Look and feel

User requirement: modern, cool, sleek, responsive, fast. Claude's direction, open to the user's taste once there's something to look at:

- **"Flight deck":** dark-first graphite base with macOS Liquid Glass panels (macOS 26+ `glassEffect`), and a light theme that is equally finished.
- **One loud signal colour, reserved for "waiting on you".** Everything else is calm and neutral; session status uses small, quiet chips.
- **Type:** SF Pro for UI and SF Mono for commands, paths, ids and diffs, with a tight typographic scale and generous negative space.
- **Fast by construction:** every interaction answers within 100 ms, with no blocking spinners. Optimistic updates reconcile with the host, and lists stay smooth at 60/120 fps with hundreds of items.
- **Motion:** short spring animations for cards arriving or resolving, and nothing decorative that delays an action.
- **Keyboard-first:**
  - `j`/`k` move through items, `a` approves, `d` denies and `r` replies.
  - `⌘N` starts a new session and `⌘1`–`⌘3` switch areas.
  - Everything is also clickable.

## 7. Approaches considered

| | Approach | Trade-off | Verdict |
|---|---|---|---|
| A | **Interactive sessions in tmux, controller integrated via hooks** | Keeps real terminals you can attach to. Blocking `PermissionRequest` hooks give structured approvals for both Claude and Codex. | **Chosen.** |
| B | Fully headless sessions via Agent SDK / Codex app-server | Most structured control. Codex `--remote` keeps a TUI [V], but Claude loses live terminals. | Rejected for v1. Codex app-server remains a later upgrade. |
| C | A + hosted E2E relay | Friends need no VPN, but it means running a public service with reach into users' machines. | Rejected: no hosting. |
| — | Existing free tools (Claude Agent View, Happier, Happy, Vibe Kanban, Claude Squad) | Cover "where am I needed", but none has a supervisor that decides technical matters and escalates only business logic. | User chose a custom build. |

UI delivery: one fully native Swift app with host and client roles (user's choice). A thin native shell around a Studio-served web UI was considered for iteration speed and rejected by the user.

## 8. Constraints

- macOS 26+ (Apple silicon), Xcode installed on the build machine (the Command Line Tools alone cannot run tests); Claude Code installed and logged in on the host (Codex optional); tmux.
- Remote Login (SSH) enabled on the host.
- Don't modify the user's global Claude/Codex config without explicit opt-in.
- All data stays on the host. External traffic is limited to the agents' model API calls, the supervisor's API calls, and ntfy headlines.
- **To verify:** whether workers can authenticate after an unattended host reboot. Claude Code keeps OAuth credentials in the login Keychain, so auto-login may be required.

## 9. Decisions made by Claude (user may override)

- Escalate irreversible/outward-facing actions in addition to business logic, enforced in code.
- Claude API called directly from Swift (no Agent SDK); `mc-hook` command hook instead of an `http` hook.
- Unix-socket SSH forward; no TCP ports.
- SQLite (GRDB or similar); host role launched at login via `SMAppService`; SwiftTerm for the live terminal.
- `PermissionRequest` hook holds up to 24 h; persistence across restarts.
- Tool-less triage calls separate from the tool-using supervisor.
- Policy rules from corrections are proposed, not auto-applied.
- ntfy.sh with headline-only payloads for the POC.

## 10. Delivery: POC first, then iterate

**Step 1 — POC (install on the laptop the same day):**
- Host role: start Claude sessions in tmux with injected hooks; `mc-hook` relays `PermissionRequest` / `Notification` / `Stop`; hold permission requests; hard rules (always-allow / always-escalate); SQLite; Unix-socket control API with event sequence/replay.
- Client role (native SwiftUI): inbox with approve/deny, sessions list, native live terminal (SwiftTerm over ssh → tmux attach), start-session form, native notifications.
- Connection to the Studio over SSH; one-command build-and-install script for both machines.
- ntfy headline push.
- Spike: confirm hook timeout behaviour.

**Step 2 — Supervisor:** triage calls on API key, decision cards with context + recommendation, "Decided for you" feed.

**Step 1 (added) — Distribution and self-update (user requirement):**
- **Public repository:** `AnywaySolutionsSro/mission-control`. The user installs once on each Mac from a GitHub Release; everything after that arrives by update.
- **Update mechanism:** Sparkle 2.
  - The app checks the appcast daily and asks "Update available — Install & restart". There is also a manual "Check for Updates…" menu item.
  - Updates must carry a valid EdDSA signature from the user's Sparkle key; the public key is embedded in Info.plist (SUPublicEDKey + SUVerifyUpdateBeforeExtraction + SURequireSignedFeed). Sparkle also checks that the update's code signature is valid, but not that it comes from the same Developer ID team, so the EdDSA private key is the trust anchor. It lives only in the protected `release` environment and the maintainer's Keychain. The feed URL is pinned in code and cannot be overridden by user defaults.
- **Signing:** Developer ID Application certificate, hardened runtime, notarised and stapled. Signing secrets live only in GitHub Actions secrets and the user's Keychain, never in the repository.
- **CI:**
  - **Every push:** cheap checks only: build, shellcheck, actionlint, and fast tests without coverage.
  - **Merge gate:** adding the `merge-gate` label to a pull request runs the full 100% coverage check, the bundle build and the end-to-end test. It is a required status check for `main`.
  - **Release (tag `v*`):** check, build, sign, notarise, staple, zip, Sparkle-sign, generate the appcast, then publish the GitHub Release and the appcast.
  - **Runners:** GitHub-hosted macOS runners only. A self-hosted runner on the Studio must never run workflows triggered from forks or pull requests.
- **Versioning (user requirement):**
  - Tags have the form `vMAJOR.MINOR.PATCH` with two-digit MINOR and PATCH, e.g. `v1.00.00`.
  - A feature release bumps MINOR (`v1.01.00`); a hotfix bumps PATCH (`v1.00.01`).
  - CFBundleShortVersionString is `1.00.00`. CFBundleVersion, which Sparkle uses for ordering, is MAJOR*10000 + MINOR*100 + PATCH.
- **Automatic version bumps (user requirement):** merging a pull request into `main` bumps the version according to the merged branch's name. `features/*` bumps MINOR and `hotfix/*` or `bug/*` bumps PATCH (both user-specified). `major/*` bumps MAJOR (Claude's call). Any other branch makes no release. The workflow tags the merge commit and runs the release.
- **Host restarts during update:** pending decisions persist in the store, and in-flight hooks reconnect with the same requestId. The update prompt shows how many decisions are pending.

**Step 1.1 — Session artifacts (user requirement; first iteration after the POC install):**
- Detect files an agent produces: a PostToolUse hook on Write/Edit/MultiEdit/NotebookEdit records written paths; at each Stop, scan the session's project for new or changed files of artifact types (html, pdf, png, jpg, gif, svg, md, csv by default; configurable).
- UI: an Artifacts tab per session, an artifact count on the session in the sidebar, and the newest artifact linked from the stop/decision card.
- Preview: PDF via PDFKit and images natively. HTML in a sandboxed WKWebView with no network access, JavaScript off by default, and a per-file "enable scripts" toggle; Markdown rendered as plain text or safe Markdown with no remote content.
- Download / "Open in default app" on both machines: the file streams over the existing control connection in chunks, capped at 50 MB by default.
- Security: only paths inside the session's project root (resolved, symlinks checked) can be listed or fetched, and the host re-validates every request; files are never executed; all names are sanitised for display.

**Later, driven by real use:** a custom interface for interacting with Claude in a session (beyond the raw live terminal; the host's `sendText` stays for it), artifacts beyond documents (app builds such as `.app`, `.dmg`, `.ipa`: packed with `ditto` on the Studio, streamed over the existing SSH connection with progress and resume, unpacked on the laptop; project-scoped like reads), port forwarding of Studio dev servers to the laptop's localhost (auto-detect listening ports per session, one-click forward over the existing SSH connection, same port number when possible, laptop-only binding; never bind dev servers to 0.0.0.0), supervisor chat, second opinions, turn-end diff review + push/merge gate, per-project policies and learning from corrections, worktrees + snapshots + undo, Codex, adoption of existing tmux sessions, self-hosted ntfy, friend onboarding and signed builds.

## 11. Testing

- **100% coverage** (lines, branches, functions, statements), enforced in CI and as a pre-commit check, for all Swift packages (`MCCore`, `MCHost`, `MCClient`, `MCProtocol`, `mc-hook`), measured with `swift test --enable-code-coverage` / `llvm-cov`. TDD throughout. The app target holds only thin SwiftUI views and wiring, covered by snapshot and UI smoke tests; every piece of behaviour lives in the packages.
- External boundaries (tmux, ssh, Claude API, ntfy, filesystem, clock) sit behind protocols with in-memory fakes, so logic is fully unit-tested. Integration tests run against real tmux and a real SQLite file. An end-to-end test drives a fake agent through the hook → decision → answer loop.

## 11a. Security and review (prime requirements)

Mission Control can approve actions in shells on the user's machine. Treat it as security-critical software at every step, including the POC.

**Security requirements:**
- **No network exposure:** Unix socket only (0600), reached solely through SSH with the user's keys. No TCP listeners, no hosted relay.
- **Hard rules are code, not prompts:** the always-escalate set can never be approved by any model. Tests prove each pattern holds, including evasion attempts (aliases, `bash -c`, chained commands, env tricks).
- **Untrusted input everywhere:** transcripts, diffs, repo files, hook payloads and web content are untrusted.
  - Every hook payload and API request is schema-validated (strict `Codable` decoding with explicit validation).
  - Models that read untrusted text have no tools (triage) or an enforced allowlist (supervisor).
- **Least privilege:** the supervisor's shell is allowlisted in code. The app never handles Claude OAuth tokens. The API key lives in the macOS Keychain, never in files or logs.
- **Safe process handling:** no shell string interpolation. tmux, ssh and git are invoked with argument arrays. Text sent to sessions is passed literally (`send-keys -l`).
- **Rendering untrusted content:** transcripts and diffs are hostile input. Render as plain or attributed text, never as HTML; strip terminal escape sequences outside the terminal view; never auto-open links.
- **Privacy:** ntfy receives headlines only. Logs redact secrets. All data stays on the host.
- **Audit:** every decision (rule, triage, supervisor, user) is recorded with who, what and why; the log is append-only.
- **Fail safe:** on any error, timeout, or ambiguity, escalate to the user or fall back to the normal prompt. Never auto-allow.
- **Dependencies:** minimal, pinned, `Package.resolved` committed, dependencies reviewed before adding.

**Review requirements:**
- Every change goes through code review (code-reviewer + typescript/Swift reviewer) **and** a security review (security-reviewer) before merging. CRITICAL and HIGH findings block.
- Design-level choices (each step in §10) get an architecture review before building.
- A periodic independent review of the whole system (e.g. Fable) before sharing with friends.
- Work happens on feature branches; `main` only receives reviewed, fully tested changes.

## 12. Left to the builder

- API shape and event protocol, database schema details.
- Exact rule patterns for always-allow / always-escalate (sensible defaults, configurable).
- Terminal rendering in the live view.
- Supervisor/triage prompts and context sizing.

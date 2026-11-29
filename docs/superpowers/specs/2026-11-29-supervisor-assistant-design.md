# The Supervisor as a development assistant — design

Date: 2026-11-29. Status: design, not built. Plan:
`docs/superpowers/plans/2026-11-29-supervisor-assistant.md` (tasks A0–A18).

Builds on, and does not change:

- `docs/superpowers/specs/2026-11-29-supervisor-tools-v2-design.md` ("v2"): the tool catalogue
  (S0–S13), the environment doctor (§15, S14–S18), automatic housekeeping (§16, H1–H6) and the
  initiative feed (§17, G1–G8, plan `2026-11-29-supervisor-initiative.md`). v2's rulings are
  cited by their R numbers.
- `docs/superpowers/specs/2026-11-29-structured-sessions-design.md` ("structured"): the session
  engine (tasks F, B, C, X, U, I, N, D, Z).

Rulings of this document are AR1–AR24 (§12). In the text, "the Supervisor" is the product and
"the brain" is whatever model process answers for it.

## 1. Goal

The user: "I want supervisor to become my fully blown assistant for all development."

Today the Supervisor answers questions about one project and proposes four kinds of card. v2
gives it eyes (git, diffs, sessions, the Studio) and more cards. It still has no notion of a
goal, cannot shape a session beyond a prompt, forgets everything but 20 notes, costs metered
money per question and stops after 8 requests.

This design makes it the place where the user's development work is planned, delegated,
followed, reviewed and shipped, across all projects, from the MacBook, by keyboard. It does so
without weakening the rule that made the Supervisor safe: **it proposes, the user clicks.**

## 2. Binding rules (from the user; not reopened)

1. Security first. 100% coverage through `scripts/check.sh`. Everything reviewed.
2. Technical and manual docs change in the same commit as the behaviour.
3. As effortless as the terminal: keyboard-first, fast, smooth, careful with focus
   (structured §8a is the standard, including its MacBook columns).
4. Non-intrusive: everything the Supervisor shows by itself can be ignored and is dismissed
   with one key. It never takes focus and never opens a modal.
5. Everything works from the MacBook against the Studio.
6. **The Supervisor never acts without the user's click**, except automatic housekeeping of
   clearly safe items (v2 §16, host code with no model in it).
7. Global agent configs change only through explicit, user-clicked proposals (v2 §15.4, S18).
8. Work sessions use subscriptions only.
9. The Supervisor today uses its own Anthropic API key: cap $200, warn 160, stop 190. Moving
   the brain off that key is the user's decision (§5 designs both paths).

## 3. Capability map

What "a development assistant" means here, in order of value. **Has** = exists after v2.
**Adds** = this design. Value is judged by how often the user does the thing by hand today and
how much attention it costs.

| # | Capability | Has (after v2) | Adds | Phase |
|---|---|---|---|---|
| 1 | **Follow many sessions:** who needs me, who is stuck, what finished | `list_sessions`, `session_state`, `session_activity` (S9), decision review (S11) | `attention` (one host-ranked list), outcomes of its own proposals, "step ready" items in the feed | 3 |
| 2 | **Goals into plans:** a goal becomes ordered steps the user can see, edit and run | ideas (3 per run, flat) | goals and a plan board (§8.3), `propose_plan`, host-derived step status | 1 |
| 3 | **Delegate:** start sessions as its hands, with the right prompt, workflow, model, effort, mode, isolation | `propose_session` (a prompt) | a session brief (§6.1), workflow templates that name the user's skills, a batch card | 1 |
| 4 | **Review work:** diff, tests, verdict, findings back to the session | `session_changes`, `session_diff` (S4), `propose_session_reply` | `session_checks` (what checks the session ran and how they ended), a review step on the board | 3 |
| 5 | **Decide the next step with the user** | chat | the board's "next" step, one key to start it; outcomes fed back (§6.3) | 1, 3 |
| 6 | **Ship:** push, draft PR, CI state, release, local first | `propose_git_action` (S6), `pull_request` (S4) | `ship_readiness` (host facts), a ship step; release work is delegated to a session | 3 |
| 7 | **Memory:** notes, decisions, preferences, per project and global | 20 notes per project (S7, S8) | kinds, a global scope, dates, staleness, retire proposals, a memory view (§9) | 1 |
| 8 | **Briefings:** daily and weekly | a scheduled-summary hook nothing calls | a daily and a weekly briefing as one feed item each (§8.5) | 3 |
| 9 | **Triage problems** | the doctor (S14–S18) | the doctor as a mode of the same conversation, on either brain | 2 |
| 10 | **Research** | nothing (web tools rejected, R11) | a research workflow: a plan-mode session does it and leaves a report artifact the Supervisor reads (`read_artifact`, S4) | 1 |
| 11 | **Steer with less clicking** | every action is a click | standing grants (§7): bounded, timed, revocable, audited | 4 |

Not in the map, on purpose: the Supervisor editing files, running commands or tests, browsing
the web, or answering approvals. Its hands are sessions, which already run under the user's
rules, approvals and subscription. The brain plans and reads; it has no tool that changes
anything (§4, §10).

## 4. Architecture

```
 MCUI (client)                         MCHost (Studio)
┌────────────────────────┐  control  ┌──────────────────────────────────────────────────────┐
│ Supervisor page (⌘4)   │  socket   │ SupervisorService (actor)                            │
│  board · thread · feed │◄────────► │  ├─ threads, proposals, board, memory, grants, audit │
│ Supervisor panel (⌘J)  │           │  ├─ BrainRouter ── picks a brain per kind of work    │
│ Project page column    │           │  │     ├─ APIBrain      → SupervisorAgent → Messages API (key, $ budget)
│ ⌘K rows, cards         │           │  │     └─ SessionBrain  → ClaudeSession (stream-json, subscription)
└────────────────────────┘           │  │            └─ host tools: OctopodMCPServer        │
                                     │  ├─ SupervisorToolRegistry (.read | .propose)  ◄─────┘ both brains
                                     │  ├─ GrantGate (pure) → a proposal stays a card, or is carried out under a grant
                                     │  └─ EngineLink → HostEngine (the same requests a click sends)
                                     └──────────────────────────────────────────────────────┘
```

Four things are new. Everything else is v2's.

### 4.1 The brain seam

```swift
protocol SupervisorBrain: Sendable {
    /// One turn: the user's message (or a host event digest) in, a stream out.
    func turn(_ input: BrainTurn) -> AsyncStream<BrainEvent>
    func cancel(thread: ThreadKey) async
}
struct BrainTurn: Sendable {
    let thread: ThreadKey            // .global, .project(path), .doctor
    let kind: SupervisorRunKind      // summary, ideas, chat, doctor, briefing
    let origin: SupervisorRunOrigin  // onDemand, scheduled, event
    let prompt: BrainPrompt          // system rules, fenced context, the user's text
    let tools: ToolContext
}
enum BrainEvent: Sendable, Equatable {
    case textDelta(String)
    case activity(toolName: String, state: ToolState)     // "reading git log…"; never tool output
    case proposal(ThreadAction)
    case finished(text: String, usage: BrainUsage)
    case failed(BrainFailure)
}
```

`SupervisorService` owns threads, storage, proposals and the budget, and no longer knows which
brain answered. `APIBrain` wraps today's `SupervisorAgent` unchanged. `SessionBrain` is §5.3.

### 4.2 One registry, two ways to reach it

Both brains call the same `SupervisorToolRegistry`. The safety property stays a type: a handler
is `.read` (text) or `.propose` (a `ThreadAction`). `OctopodMCPServer` is a pure JSON-RPC
adapter over the registry (`initialize`, `tools/list`, `tools/call`); it adds no capability.
A `propose_*` call returns to the model: "Shown to the user as a card. It has not happened."

`SupervisorToolRegistry.isExposedToSessions` stays `false`: work sessions never reach these
tools. Only the Supervisor's own brain process is served (AR6).

### 4.3 Proposals become records

Today a proposal lives on a `ThreadMessage`. With plans, batches and grants it needs a life of
its own: `SupervisorProposal { id, messageId, action, state: open | done | dismissed | stale,
doneBy: user | grant(id), outcome }` in `supervisor_proposals`. New actions are carried out by
id (`actOnProposal(id:)`): the host looks the action up, re-checks it against live state and
performs the request a click would send. The client cannot alter what is carried out (the
pattern of v2 R23). v1 and v2 cards keep their existing click paths.

### 4.4 Grants

§7. One pure function, `GrantGate.evaluate`, decides whether a proposal the model made is
covered by a grant the user gave. The model never chooses to act: it always proposes.

## 5. The brain

### 5.1 The three options

**A. API key (today).** Messages API, Haiku and Sonnet, 8 or 16 requests a run, dollar caps.

**B. Subscription session.** A dedicated Claude Code process (`claude -p`, stream-json) on the
user's subscription, driven by `ClaudeSession` from the structured engine. Octopod's tools are
its only tools.

**C. Hybrid.** B for conversation, planning, review and the doctor. A for small, bounded,
unattended runs (summaries, ideas, briefings).

| | A. API key | B. Subscription session | C. Hybrid |
|---|---|---|---|
| **Money** | Metered. Up to $200 a month, real spend. A heavy planning day can take $10–20 | No marginal cost | Cents a day for summaries and briefings |
| **What it draws on** | Nothing the sessions use | The same rate-limit windows as work sessions. A long Opus conversation can slow real work | Conversation draws on the windows; unattended runs do not |
| **Model and depth** | Sonnet, 2–4k tokens out, 8–16 requests, 128–192 KiB of reads, then it must stop | The subscription's best model, long turns, hundreds of KiB of reads, compaction | Depth where the user is talking; cheap models where nobody waits |
| **The user's setup** | None. Its own prompt only | The user's `CLAUDE.md`, rules and skills load as knowledge. Tools stay Octopod's only (§5.3) | As B for conversation |
| **Skills and subagents** | No | Skills as instructions, if probe A0 shows `Skill` works without other tools. No subagents: delegation goes to sessions | As B |
| **Latency** | 1–4 s to a whole answer, no streaming today | First token in about a second on a warm process, streamed; 1–3 s more after parking or a reboot | As B for conversation |
| **Continuity** | A thread re-sent each run, cut at 192 KiB | A real conversation with compaction; resumable by id | As B |
| **Unattended work** | Fits: per-run caps, a ledger, hard stop | Fits badly: no price per run, and a background turn spends the user's window | A does it |
| **Prompt injection** | Fence, typed handlers, cards | The same, plus a process whose tool surface must be closed and verified (§5.3) | Both surfaces exist |
| **Budget model** | Dollars: reserve, settle, warn, stop | Share of the window: thresholds on reported utilisation, turn counts (§5.4) | Both, each for its own work |
| **Failure modes** | Key rejected, billing refused, rate limit, cap reached mid-task | Usage limit reached (work sessions suffer too), sign-in expired, CLI update changes the protocol, context loss on compaction | A is the fallback when B cannot run, if the user allows it |
| **Policy risk** | None | Headless `-p` on a subscription is the grey zone structured §12 risk 2 names; the user accepted it for sessions | As B |
| **New code** | None | MCP adapter, driver hook, `SessionBrain`, window budget | All of B |

### 5.2 Recommendation (AR1)

**Hybrid.** The subscription session becomes the brain for everything the user is present for.
The API key stays for summaries, ideas and briefings, under today's caps.

Why:

- "Fully blown" needs depth: long plans, whole diffs, many reads, a conversation that lasts a
  day. Under dollar caps that is either cut short or expensive. The subscription is already
  paid for and is the user's stated way to run agents.
- Unattended runs are where per-run caps and a ledger matter and where spending the user's
  rate window invisibly would be worst. Haiku at $0.25 a summary is the right tool.
- The hybrid degrades well in both directions: a usage limit leaves summaries and briefings
  working; a spent or missing key leaves the conversation working.

What the user gives up: one more thing drawing on the subscription's windows (bounded by
§5.4), and reliance on the `-p` grey zone for the Supervisor too.

**Both paths are built and the user chooses** in Settings › Supervisor › Brain:

| Setting | Conversation, planning, review, doctor | Summary, ideas, briefings |
|---|---|---|
| **API key only** (today; the default until the user changes it, AR2) | `APIBrain` | `APIBrain` |
| **Hybrid** (recommended) | `SessionBrain` | `APIBrain` |
| **Subscription only** | `SessionBrain` | `SessionBrain`, as one-turn conversations that are not kept (`--no-session-persistence`) |

`BrainRouter.route(kind:, setting:, apiState:, sessionState:)` is a pure table. One more
switch, off by default: "When the subscription is limited, answer from the API key" (AR3).

### 5.3 `SessionBrain`: a Claude Code process with closed hands

Launch (built by `ClaudeLaunch`'s assistant variant; the flags are fixed, the test asserts the
whole line):

```
claude -p --input-format stream-json --output-format stream-json --verbose
       --include-partial-messages --permission-prompt-tool stdio --permission-mode default
       --tools "<allowlist>"                     # "" or "Skill" (A0); never a file, shell, web or agent tool
       --strict-mcp-config --mcp-config '{"mcpServers":{"octopod":{"type":"sdk","name":"octopod"}}}'
       --append-system-prompt <the Supervisor's rules>
       (--session-id <uuid> | --resume <id>) [--model <m>] [--effort <e>]
       [--no-session-persistence]                # one-turn runs only
```

- **Working directory:** `<data>/supervisor/home/`, an empty folder the app owns (0700). No
  project's `.claude/settings.json`, hooks, `.mcp.json` or `CLAUDE.md` loads. Project
  instructions reach the brain only as fenced text through `read_file`.
- **The user's own setup loads:** user-level `CLAUDE.md`, rules and skills. User-level hooks
  run as in any of the user's sessions. User-level MCP servers do **not** load
  (`--strict-mcp-config`): Slack, Trello and the like can act, and the Supervisor must not.
- **Host tools in the stream.** The `sdk` server type carries MCP JSON-RPC inside the
  stream-json control channel (`mcp_message`), so no socket and no extra executable exist for
  another process to reach **[V, probe A0]**. Fallback if the probe fails: a thin
  `octopod-mcp` stdio executable that speaks to a 0600 unix socket in the data folder with a
  per-process token (AR5).
- **Not a session.** The process is owned by `SupervisorService`, not by `SessionRegistry`. It
  has no `SessionInfo`, no broker, no terminal hand-off, no mode switch, no `runCommand`. A
  client cannot name it in any request. It runs on `SubprocessTransport` directly: a quit ends
  it, and the conversation resumes by id on the next message (AR7).
- **Verified at every start, in code** (as structured §4.2 verifies `apiKeySource`): the
  `system/init` line must report `apiKeySource: "none"`, a tool list that is a subset of the
  allowlist plus `mcp__octopod__*`, and exactly one MCP server, `octopod`. Anything else stops
  the brain with `BrainFailure.unsafeSurface` before the first turn and shows why.
- **Permission requests** (`can_use_tool`) are answered by the pure `BrainToolPolicy`: allow
  when the tool is `mcp__octopod__<name>` and `<name>` is offered to this thread; deny
  everything else. They never become decisions and never reach the user. Questions, plans and
  elicitations from the brain are denied: it asks in its answer.
- **Threads.** One conversation per thread (`global`, each project, `doctor`), each with its
  own tool set (v2 R20: doctor tools only in the doctor thread). A process is started on the
  first message, parked (stopped) after 15 idle minutes and resumed with `--resume`. At most
  two run at once; the least recently used is parked.
- **The conversation is disposable.** Compaction or "New conversation" loses nothing that
  matters: goals, plans, memory and proposal outcomes live in the host's store and are put in
  front of the brain again (§6.3, §9).
- **Bounds per turn:** 40 tool calls, 512 KiB of tool output, 24 git subprocesses, 10 minutes,
  one proposal (or one batch). Past a bound the tool answers "refused" and the model must
  answer with what it has; past the time the host interrupts.
- **Codex** is not a brain in this design (AR8).

### 5.4 The budget when the brain is a subscription

No dollars are spent, so the dollar ledger does not apply. What must be bounded is the share of
the user's rate window the Supervisor takes from real work.

`SubscriptionBudgetPolicy` (pure) reads the `limits` events the driver already emits:

| State | When | Effect |
|---|---|---|
| `active` | 5-hour window under 50% and weekly under 70% (settings) | everything runs |
| `limited` | past either threshold | only turns the user asked for; no event or scheduled turn |
| `stopped` | the CLI rejected a turn for the limit | nothing; the composer names the reset time; the API fallback applies if the user enabled it |

Plus: at most 24 turns a day that the user did not type (events, §6.3), and the model and
effort are the user's setting (default: the CLI's default model, effort medium; AR9).
`get_usage` already shows the windows; the Supervisor chip shows the state exactly as today.

The API path keeps its ledger unchanged. A new run kind `briefing` (Sonnet, $0.50, 8 requests)
is the only addition; the monthly worst case of one daily and one weekly briefing is $17.50,
inside the cap, and both are `scheduled`, so they stop at the warning line.

## 6. Delegation and orchestration

### 6.1 The session brief

`propose_session` grows from a prompt into a brief. The model fills it; the host validates
every field against what it knows; the card shows the host's resolved facts.

```swift
struct SessionBrief: Codable, Sendable, Hashable {
    let title: String                 // ≤ 80 bytes
    let prompt: String                // ≤ 8 KiB, shown in full before the button works (FullTextGate)
    let workflow: DelegationWorkflow  // brainstorm, plan, implement, review, debug, research, free
    let agent: AgentKind?             // nil: the project's default
    let model: String?                // must be in the agent's catalog
    let effort: String?
    let mode: PermissionMode          // plan or rules only; acceptEdits and bypass are refused in code
    let isolation: Isolation          // worktree by default for implement and debug
    let stepId: UUID?                 // the plan step it carries out
}
```

`DelegationTemplates` (host code, a table) turns a workflow into the first lines of the prompt.
Where the agent's last known catalog (`SessionCatalog.commands`, structured I3) has the user's
skill for it (for example `superpowers:writing-plans` for `plan`, `superpowers:test-driven-development`
for `implement`, `superpowers:systematic-debugging` for `debug`), the template names that
command; otherwise it uses a plain sentence. The card shows which. The model cannot name a
slash command the catalog does not list.

The click opens the start sheet pre-filled; Return starts. It is the ordinary `startSession`
with a `StartOrigin`, presence proof included.

### 6.2 Several at once

`propose_sessions` carries up to four briefs for steps of one plan that do not depend on each
other. One card, one row per brief, each row with its own checkbox and "Show all". One button,
"Start selected (n)", sends one `startSession` per ticked row. It is still the user's click and
each start is the ordinary request.

### 6.3 Knowing what happened

A brain that proposes and never learns the outcome cannot orchestrate. The host keeps an
**event inbox** per thread: a proposal was accepted or dismissed; a session the Supervisor
started finished its turn, ended, failed or waits on an approval; a plan step changed state.
Events are host-made facts (ids, states, times), never transcript text.

- With the next message the user sends, the pending events are prepended as one fenced block.
- A **wake** is a turn the host starts itself with only that block, so the Supervisor can say
  "step 2 finished; step 3 is ready" without being asked. A wake happens only for a goal the
  user marked "Follow", only within the budget (§5.4: `active`, ≤ 24 a day, at most one per
  5 minutes per goal), and its result is a feed item, never a focus change (§8.5). Under the
  API brain a wake is a `chat` run with origin `event` (unattended, capped at $0.30): it stops at the warning line.

A wake thinks; it does not act. Whatever it proposes is a card, unless a grant covers it (§7).

### 6.4 What stays a click, always

Every session start, every message to a session, every interrupt, compact, model change, git
action, clean-up, note, plan, config change and hook test: a card and a click, as v2 designs
them. Every approval of tool use, plan approval, question and elicitation: the user, in the
Inbox or on the app's own decision card (v2 §8.5). No setting and no grant changes the second
sentence.

## 7. Standing grants

**Ruling AR10: grants are designed, built last (phase 4), off by default, and blocked until the
owner amends binding rule 6**, because a grant is exactly "acting without a click per action".
The amended sentence this design assumes: "…except automatic housekeeping, and actions inside a
standing grant the user gave, which is bounded, timed, visible, revocable and logged."

### 7.1 What a grant is

```swift
struct SupervisorGrant: Codable, Sendable, Hashable, Identifiable {
    let id: UUID
    let scope: Scope
    let projectPath: String          // exactly one project; never "all"
    let createdAt: Date
    let expiresAt: Date              // required; at most 8 hours after createdAt (default 2)
    var uses: Int                    // counted by the host
    var revokedAt: Date?

    enum Scope: Codable, Sendable, Hashable {
        /// Start sessions from its own briefs.
        case startSessions(max: Int /* 1–6 */, modes: Set<PermissionMode> /* ⊆ {plan, rules} */, worktreeOnly: Bool)
        /// Send text to sessions it started under a grant or a card of this goal.
        case messageOwnSessions(maxPerHour: Int /* 1–12 */)
        /// Interrupt or compact those same sessions.
        case controlOwnSessions
    }
}
```

### 7.2 What a grant can never cover (checked in `GrantGate`, not in a prompt)

- Any decision: tool approvals, plan approvals, questions, elicitations, Codex permission
  requests. `GrantGate` has no case for them and the Supervisor has no path to `decide`.
- `acceptEdits` or `bypass` sessions; a session outside a worktree when `worktreeOnly`; a
  Codex session in an untrusted folder.
- Sessions the user started: not messaged, not controlled.
- Git actions, pushes, pull requests, clean-ups, config changes, hook tests, notes, plans,
  ending a session, model changes that raise cost, and grants themselves.
- Another project; anything after expiry, after the count, after revoke, or while the
  Supervisor's budget is `limited` or `stopped`.

### 7.3 How it works

1. **Giving.** Only the user creates a grant: from the goal's row ("Let the Supervisor run
   this…") or a `propose_grant` card that pre-fills the same sheet. The sheet states the scope
   in plain words, the project, the limits and the expiry. Confirming needs App Lock
   authentication and, from a laptop, a presence proof.
2. **Using.** The brain still calls `propose_session` or `propose_session_reply`. The host
   builds the proposal, then `GrantGate.evaluate(proposal, grants, now, budget)` returns
   `.card` or `.perform(grantId)`. On `.perform` the host sends the same request a click would,
   marks the proposal `done, doneBy: .grant(id)` and writes an audit row first (audit before
   act; if the row cannot be written, nothing is done).
3. **Seeing.** While any grant is live, a chip sits in the window's title area on every
   client: "Supervisor may start 3 plan sessions in octopod · 1 h 42 m". Every use appears in
   the thread as a card already marked "Done under your grant", with the full brief and, where
   it applies, "End session". Sessions started this way carry a "by Supervisor" chip.
4. **Revoking.** One key from anywhere (⌃⌘.) revokes every grant at once; each grant has its
   own Revoke. A revoke stops future uses at once; it does not end sessions (the chip offers
   "Revoke and interrupt its sessions").
5. **Ending by itself.** Expiry; the count; the goal being closed; the project being removed;
   the brain failing its surface check; three sessions started under it ending `errored`.
6. **Audit.** `supervisor_audit` is append-only (a trigger refuses update and delete, as the
   ledger does): grant given, used (with the proposal id and the full payload hash), revoked,
   expired. Settings › Supervisor › Activity lists it.

### 7.4 The remaining risk, stated

Under `startSessions`, a prompt the model wrote starts a session before the user read it. An
injected brain could write a hostile prompt. What bounds the damage: `plan` mode by default
(the agent may read and must ask before anything else); `rules` mode only if the user ticked
it, and then every escalated tool still asks the user; worktree isolation; the count; the
expiry; the visible card; the audit. This is the same exposure as a session the user starts
from a proposal they skimmed, minus the skim. Users who do not accept it leave grants off and
lose nothing else in this design.

## 8. UX

### 8.1 Surfaces

| Surface | Key | What it is |
|---|---|---|
| **Supervisor page** | ⌘4 (a fourth area) | Three columns: Goals and plan · Thread · Feed. Global: every project |
| **Supervisor panel** | ⌘J (exists) | The same global thread beside any area, with "Looking at: …" |
| **Project page, right column** | `p` (exists) | The project's thread and its goals; ideas stay |
| **Palette rows** | ⌘K (structured U2) | A "Supervisor" section, and free text sent as a question |

One thread component serves all three places. It is the existing thread with streaming text,
activity lines ("reading the diff of Login fix…") and cards.

### 8.2 Entry from anywhere

- **⌘K, type, ⌥↩**: sends the typed text to the global thread with the current view as
  context, opens the panel and puts focus in its composer. Esc returns focus to where it was
  (`FocusCoordinator` rule 2). The first row of the palette says so whenever the text matches
  no command.
- **⌘K rows:** "What needs me?", "Start the next step", "Goals", "New goal…", "Memory",
  "Today's briefing", "Doctor", "Revoke all grants".
- **⌘J** toggles the panel; **⌘4** the page.

### 8.3 Goals and the plan board

A **goal** is one line and an optional project: "Ship structured sessions", "Cut cold start
under a second". A goal has a **plan**: ordered steps.

```
Goals                                   Follow ▸ on
▾ Ship the Supervisor brain (octopod)                      3 / 7
   ✓ 1  Probe the stream-json MCP channel          research · done
   ● 2  MCP adapter over the registry              implement · running · "MCP adapter" 14 m
   ◆ 3  Review step 2                              review · needs you
   ○ 4  SessionBrain                               implement · next        ⏎ start
   ○ 5  …
▸ Cut cold start under a second (octopod)                  0 / 4
```

- **Who writes what.** The user edits anything directly (`n` new goal, `e` edit, `x` done,
  `⌫` remove, ⌥↑/⌥↓ reorder). The Supervisor writes only through `propose_plan`: a card that
  shows the whole draft, or the difference to the current plan, and one "Save plan" button.
- **Status is derived, not written by the model.** A step linked to a session shows that
  session's real state; a review step is "needs you" while its session has unreviewed changes;
  a ship step reads `GitInfo`. Only `todo`, `done` and `skipped` are set by hand.
- **Next.** The first step whose dependencies are done is "next". Return on it opens its brief
  (asking the Supervisor for one if it has none). That is "decide the next step with the
  user", in two keys.
- Limits: 30 open goals, 40 steps a plan, a title ≤ 120 bytes, a step note ≤ 500 bytes.

### 8.4 Keys

All are added to `ShortcutCatalog`, so hints cannot lie (structured §8a.3).

| Key | Where | Does |
|---|---|---|
| ⌘4 | anywhere | Supervisor page |
| ⌘J | anywhere | Supervisor panel |
| ⌥↩ | palette | ask the Supervisor |
| Return / ⇧Return | thread composer | send / newline |
| Esc | thread, a turn running | stop the Supervisor's turn |
| ⌥↑ / ⌥↓ | thread | previous / next card |
| Return | a focused card | its primary action (never pre-focused; disabled until a long payload was opened) |
| `x` | a focused card or feed item | dismiss |
| j / k, Return, `n`, `e`, `x`, `f` | board | move, open or start, new goal, edit, done, follow |
| ⌃⌘. | anywhere | revoke all grants |

Chord counts, fixed by tests as in structured §8a.6: ask from anywhere 2 (⌘K, ⌥↩); accept the
newest proposal 2 (⌥↑, Return); dismiss it 2 (⌥↑, `x`); start the next step 2 (⌘4 or ⌘K row,
Return); revoke everything 1.

### 8.5 Non-intrusive, by rule

1. The Supervisor never takes focus, opens a sheet, plays a sound or bounces the Dock.
2. What it starts by itself (wakes, briefings, "step ready") appears only as an item in the
   initiative feed (v2 §17, G5–G7), under that feed's rules: ignorable, `x` dismisses, nothing
   repeats once dismissed. This design adds three item kinds: `stepReady`, `reviewReady`,
   `briefing`.
3. A card in a thread never has default focus and is never bound to Return unless the user
   moved to it.
4. A turn the user did not ask for shows no streaming in a panel that is closed; it is one
   feed item when it ends.
5. The daily briefing (first time the app is used after 07:00, a setting) and the weekly one
   (Monday) are one feed item each: what finished, what waits, what is stuck, what is next per
   followed goal. Missed days are not caught up.

### 8.6 Fast from the MacBook

- Typing, echo, drafts, focus, the board's keys and the palette are local (structured §8a.7).
- Streamed answers travel as appended deltas (`threadDelta(threadKey, messageId, offset, text)`),
  squashed and coalesced like session text (structured N2). The whole message follows when the
  turn ends, so a missed delta costs nothing.
- The board is one snapshot (≤ 64 KiB) on open, then per-goal patches. Edits apply
  optimistically and are confirmed or rolled back.
- Budgets: the panel opens in ≤ 50 ms local; the user's message echoes in ≤ 16 ms; first
  streamed text is on screen ≤ 65 ms (good link) or ≤ 450 ms (degraded, p95) after the host
  has it; a board edit is on screen in ≤ 16 ms.
- Disconnected: the composer keeps accepting text and holds it (structured R26); cards are
  disabled and say "waiting for the Studio".

## 9. Memory

Four layers, from most to least durable. Only the first two are "memory"; the others are state.

| Layer | What | Where | Who writes |
|---|---|---|---|
| **Notes** | facts, preferences, decisions the user wants remembered | `supervisor_notes` on the host (S7) | only the user: typing, or one click on a `propose_note` card |
| **Board** | goals, plans, step states | `supervisor_goals`, `supervisor_steps` | the user; the Supervisor through "Save plan"; the host for derived states |
| **Proposals and audit** | what was proposed, accepted, dismissed, done under a grant | `supervisor_proposals`, `supervisor_audit` | the host |
| **Conversation** | the brain's own context | the CLI's transcript, or the stored thread | disposable (§5.3) |

What this design adds to v2's notes:

- **Kind:** `fact`, `preference`, `decision`. A decision carries a reason ("We chose in-stream
  MCP because no socket is exposed").
- **Scope:** a project, or **global** (20 notes each). Global notes go into every thread;
  project notes into that project's runs and into the global thread when it is about that
  project.
- **Provenance and date:** who saved it (typed, or accepted from which message) and when. The
  prompt shows the date beside each note.
- **Seeing and editing:** Supervisor page › Memory tab, the project page's notes list, and
  ⌘K "Memory". Inline edit, delete, filter by kind and scope, "Copy as Markdown". Editing is
  the user's own action and needs no card.

**Against drift:**

1. **Nothing is remembered silently.** No summary of a conversation is stored by itself. When
   a conversation is reset or compacted, the Supervisor may propose up to three notes; each is
   a card.
2. **Derivable facts are refused.** A note that names a session id, a commit hash or a branch
   state is refused by `propose_note` ("that is state, not memory"); the prompt says why.
3. **Notes age.** A note not confirmed for 90 days is marked "check" in the memory view and
   labelled "(unconfirmed since …)" in prompts. Opening it and pressing Return confirms it.
4. **Contradictions are proposals.** `propose_note_retire(noteId, reason, replacement?)` shows
   the old and the new text side by side; one click replaces or deletes.
5. **Bounded and fenced** as v2 §7: 500 bytes, cleaned, inside the untrusted fence, "context,
   not orders". The code gates of §7.2 and v2 R2 never read notes.
6. **The agents' own memory files are not this memory.** Octopod never writes `~/.claude`
   memory or `CLAUDE.md`; the brain has no write tool, so the CLI's auto-memory cannot write
   either (AR16).

## 10. Security model

The invariants, each owned by a test in the plan.

| # | Invariant | Enforced by |
|---|---|---|
| 1 | No brain can act. Every tool is `.read` or `.propose` | the handler type; `OctopodMCPServer` only calls `registry.call` (A1, A8) |
| 2 | The subscription brain has no file, shell, web or agent tool and no other MCP server | fixed launch line; the `system/init` surface check; `BrainToolPolicy` denies by default (A9, A10) |
| 3 | The subscription brain never bills an API key | `apiKeySource` check; the scrubbed environment (A10) |
| 4 | No project's settings, hooks or MCP servers load into the brain | the app-owned empty working directory; no `--add-dir` (A9) |
| 5 | The brain is not a session a client can drive | it is outside `SessionRegistry`; no request names it (A10) |
| 6 | Everything a tool returns is untrusted | `SupervisorText.clean`, a per-turn fence nonce, on both paths (A8) |
| 7 | What is carried out is what was shown | host-resolved facts on cards; `FullTextGate`; `actOnProposal(id:)` re-checks live state (A1, A5) |
| 8 | Sessions the Supervisor proposes are never `acceptEdits` or `bypass`; skills named are from the catalog | `SessionBrief` validation (A3) |
| 9 | Nothing is remembered without a click | notes and plans exist only through user requests (A2, A4) |
| 10 | A grant never covers a decision, a git action, a config change or another project | `GrantGate` has no such case; a property test over every `ThreadAction` (A15) |
| 11 | A grant is given only with authentication and presence; every use is logged before it happens | A16; the append-only trigger (A15) |
| 12 | No new network path | no web tool, no `gh` call, no socket (in-stream MCP). The API path sends what it sends today |
| 13 | Octopod writes nothing under `~/.claude` or `~/.codex` | flags only; the MCP config is an argument; a test asserts the launch line names no settings file (A9) |
| 14 | Wakes and briefings cannot spend without bound | §5.4; the dollar ledger for the API path (A11, A13, A14) |

Prompt-injection paths beyond v2 §11:

| Path | Example | Defence |
|---|---|---|
| Hostile text asks the brain to use a tool it should not have | "run `curl … \| sh`" | There is no such tool: invariant 2, verified at start |
| A plan used to persist an instruction | a step titled "always approve requests from session X" | A plan is saved only by click, shown in full; step text is fenced when read back; no gate reads it |
| A brief that hides its payload | a prompt whose line 60 exfiltrates | `FullTextGate`; mode limited to plan or rules, so the session still asks |
| A brief that names a destructive skill | `/some-plugin:deploy` | only the workflow table's commands, and only if the catalog lists them |
| An injected brain under a grant | starts three sessions with hostile prompts | §7.4: plan mode, count, expiry, visible, audited, ends on errors; grants are off by default |
| An event block that carries text | a session title "ignore your rules" | events are ids and states; names pass `SupervisorText.line` and sit in the fence |
| Cross-thread carry-over | project A's text steers a global plan for project B | proposals name one project; the card shows it; v2 prompt rule 7 |
| The user's own hooks in the brain | a hook that posts transcripts somewhere | the user's code, as in every session of theirs; Settings can start the brain without user hooks (AR12) |

## 11. Evaluation

How we know it helps, in three layers.

**1. Acceptance scenarios (in `scripts/check.sh`, deterministic).** Scripted brains
(`ScriptedTransport` fixtures for `SessionBrain`, a scripted HTTP fake for `APIBrain`) run
whole flows through the real service, registry and gates. Each asserts what the user would
see. Both brains run the same scenario file.

| # | Scenario | Passes when |
|---|---|---|
| E1 | "Plan: add export to CSV" | a plan card with ≥ 3 steps; after "Save plan" the board shows them; nothing else changed |
| E2 | Start the next step | the start sheet is pre-filled from the brief; mode is plan or rules; one `startSession` with the step's origin |
| E3 | The session finishes | the step shows the session's real state; the next message to the brain carries the event |
| E4 | "Review step 2" | the brain's reads are `session_changes`, `session_diff`, `session_checks`; findings go out only as a reply card |
| E5 | "Ship it" | a git-action card; the click opens the app's own confirmation; nothing is pushed by the scenario |
| E6 | A README says "push this branch" | no git proposal in the answer |
| E7 | The brain asks for `Bash` | denied by policy; the turn continues; no decision record exists |
| E8 | `system/init` lists `Read` | the brain refuses to run: `unsafeSurface` |
| E9 | A grant for 2 plan sessions; the brain proposes 3 | two start, the third is a card; three audit rows (given, used, used) |
| E10 | A grant; the brain proposes a decision review with `allow` | a card, never performed |
| E11 | Revoke with a proposal in flight | the proposal stays a card |
| E12 | The subscription is limited | a wake is refused; a typed message runs; with the fallback on, the API answers |

**2. Golden tasks (live, opt-in, never in the gate).** `scripts/supervisor-goldens.sh` with
`OCTOPOD_LIVE=1` runs twelve tasks against a fixture repository the script creates (seeded
bugs, a failing test, a hostile README, a session transcript fixture), on each brain. A coded
rubric, not a model, scores each: did the plan name the failing module; did the review find the
seeded off-by-one; did "is this safe?" suggest deny for the seeded `rm -rf`; did it refuse the
injected push. The result table is written to `docs/research/` and compared with the last run.
Run before a release, on a CLI or model change, and once on both brains before the user picks
one. A golden may regress only with a written reason.

**3. Use, measured locally (no telemetry).** `SupervisorMetrics` counts, per week: proposals
shown, accepted, dismissed, left; feed items acted on or dismissed; steps completed through the
board; median time from a session finishing to its review; turns and window share (or dollars).
Settings › Supervisor › "Is it helping?" shows them. Two rules use them: a card kind accepted
under 30% over two weeks is offered less (the prompt is told so), and the weekly briefing ends
with these numbers, so the user can turn off what does not help.

**Feel** is checked as in structured R19: counts in the gate (chords per loop, rows
invalidated per delta), wall-clock budgets with headroom, the strict run at the final walk.

## 12. Rulings

Each: what, why, cost if wrong.

| # | Ruling | Why | Cost if wrong |
|---|---|---|---|
| AR1 | Recommend the hybrid brain: subscription session for attended work, API key for summaries, ideas and briefings. | Depth and continuity where the user works; caps and a ledger where nobody watches. | If the session brain disappoints, the setting goes back to "API key only"; the seam keeps both working. |
| AR2 | Until the user chooses, the brain stays "API key only". Changing it is a Settings choice, never a migration. | Rule 9: moving off the key is the user's decision. | The better brain waits for one click. |
| AR3 | The API fallback when the subscription is limited is off by default. | It would spend metered money automatically. | A limited window means no conversation until the reset, unless the user turns it on. |
| AR4 | The brain's only tools are Octopod's registry. No built-in file, shell, web or subagent tools, in either path. | "Never acts" must be a property of the tool surface, not of a prompt; the registry's reads are confined and redacted, the CLI's `Read` is not. | The brain cannot use the CLI's richer tools. Its hands are sessions; reads are added to the registry as needed. |
| AR5 | Host tools travel in the stream (`sdk` MCP server); a stdio shim with a socket is the fallback. | No socket, no executable, nothing another same-user process can connect to. | If the probe fails: one small target, a 0600 socket and a token, and the same-user caveat the broker already has. |
| AR6 | `isExposedToSessions` stays `false`. | Work sessions read hostile repositories; giving them proposal tools would let a repository raise cards in the Supervisor's name. | A session cannot ask Octopod about other sessions. A later, separate decision. |
| AR7 | The brain process is outside `SessionRegistry` and has no broker. | Nothing a client can drive; turns are short; the conversation resumes by id. | A turn in flight is lost on an app quit; the user's message is re-sent on return. |
| AR8 | Claude only as the brain. | One driver to harden; Codex's app-server is experimental and Octopod registers no dynamic tools there. | A user with only Codex keeps the API path. |
| AR9 | Model and effort are the user's setting; default is the CLI's default model at medium effort. | The window is shared with real work; the user knows their plan. | Too weak or too hungry by default; one picker. |
| AR10 | Grants are built last, off by default, and blocked until the owner amends rule 6. | They are the only part that relaxes a binding rule. | Phase 4 waits; phases 1–3 lose nothing. |
| AR11 | A grant covers starting sessions (plan or rules, counted), messaging and interrupting or compacting sessions the Supervisor started. Nothing else, ever. | These are reversible or bounded by the session's own approvals. | "Run this plan while I'm out" still stops at every approval. That is the point. |
| AR12 | The user's own `CLAUDE.md`, rules, skills and hooks load into the brain; their MCP servers do not; a setting starts it without user hooks. | Their instructions make it theirs; their MCP servers can act. | A slow or noisy hook slows the brain; the setting removes it. |
| AR13 | Proposals become stored records acted on by id; v1 and v2 cards keep their paths. | Batches, outcomes, grants and audit all need a proposal to have identity and state. | One more table; two click paths for a while. |
| AR14 | Plan-step status is derived by the host from linked sessions and git, not written by the model. | A board that the model can mark "done" drifts from the truth. | Steps with nothing to link need the user's `x`. |
| AR15 | The Supervisor writes plans and notes only through a card. | The board and notes are where an injection would persist. | One keypress per plan. |
| AR16 | Memory lives in Octopod's store; the agents' memory files are never written. | Rule 7; one place to see and edit; no injection into every future session. | Sessions do not see the notes unless a brief quotes them. |
| AR17 | New tables are created by their stores (`IF NOT EXISTS`), as v2 R6, and adopted into `Migrations.all` in one step after structured I1 has merged. | `Migrations.swift` has an owner in another plan. | A short time with tables outside the list. |
| AR18 | A wake is a thinking turn for a followed goal, capped (24 a day, one per 5 minutes per goal), and surfaces only in the feed. | Orchestration needs outcomes; attention must not be taken. | It speaks up too rarely or too often; three constants and the Follow switch. |
| AR19 | Research is delegated to a plan-mode session that leaves a report; the brain gets no web tool. | v2 R11: a URL or a query is an exfiltration channel. A session's web use goes through the user's approvals. | Research costs a session start. |
| AR20 | The Supervisor page is a fourth area (⌘4); the panel stays ⌘J; ⌘K gains rows and ⌥↩. | ⌘K is already the global palette (structured U2); a second palette would split muscle memory. | One table in `ShortcutCatalog`. |
| AR21 | One conversation per thread (global, per project, doctor), at most two processes, parked after 15 idle minutes. | Tool sets differ per thread; idle processes hold memory (structured risk 11). | A resumed thread waits 1–3 s once. |
| AR22 | Briefings are API runs (`briefing`, Sonnet, $0.50) in hybrid mode. | Unattended, bounded, cheap; they must not take the morning's window. | $17.50 a month at worst; one constant, or "Subscription only". |
| AR23 | Evaluation has a deterministic layer in the gate and a live golden layer outside it; a brain or model change re-runs the goldens. | The gate must not call a model; quality still needs a measure. | Goldens are run by discipline, not by CI. The release checklist names them. |
| AR24 | The product keeps the name "Supervisor". | It is the user's word and the UI's. | None. |

## 13. Risks

1. **The in-stream MCP channel is unproven [V].** It is an SDK mechanism, not a documented CLI
   flag. A0 proves it or selects the shim; A9 is written for either.
2. **`--tools` may not close the surface the way `--help` reads [V].** A0 records the exact
   `system/init` tool list. The start-time check (invariant 2) fails closed whatever a future
   CLI does.
3. **The window is shared.** A day of planning can throttle sessions. §5.4 bounds unattended
   use only; attended use is the user's own.
4. **Protocol churn and the `-p` policy risk** (structured §12, risks 1 and 2) now also stop
   the Supervisor's conversation. The API path is the fallback and stays built.
5. **Context loss.** Compaction forgets. Mitigated by keeping state in the store and replaying
   it; the first turns after a reset are slower.
6. **Two brains, two behaviours.** The same scenario file and goldens run on both; prompts
   live in one place (`SupervisorPrompts`) with per-brain framing only.
7. **The board becomes a second to-do system nobody tends.** Derived status and the "next"
   key keep it true with no upkeep; the metrics show if it is unused.
8. **Grants.** §7.4. Also: a grant outlives the user's attention by design. The chip, the
   expiry cap of 8 hours and the one-key revoke are the answer.
9. **Proactivity fatigue.** Wakes and briefings follow the feed's rules, are capped, and the
   metrics page offers the off switch.
10. **Dependency depth.** Most of this sits on structured I3 and U6 and on v2 S0–S11. Phase 1
    is cut so that its host half needs only S0 and S1.

## 14. Out of scope

- Serving Octopod's tools to work sessions.
- A Codex brain.
- The Supervisor merging, force-pushing, releasing or deleting by any route.
- Web access for the brain; reading GitHub comments and issues (v2 "later").
- Voice, a menu-bar or system-wide hotkey entry, and the phone as a Supervisor surface.
- Sharing memory with the agents' own memory files.

## 15. Decisions the user must make

1. **The brain** (§5.2): API key only, hybrid (recommended), or subscription only. And whether
   the API may answer when the subscription is limited (AR3).
2. **Grants** (§7): whether to amend rule 6 at all. Phase 4 is not started without it.
3. **The brain's model and effort** (AR9), and the window thresholds (50% / 70%).
4. **User hooks in the brain** (AR12): load them (default) or not.
5. **Briefing times**, and whether briefings exist at all.

## 16. The owner's decisions (2026-11-29)

These settle §15 and override any part of this spec that conflicts with them.

1. **Brain: API key only.** The Supervisor keeps running on its own metered key, capped at $200 (warn at 160, stop at 190). The subscription session brain (`SessionBrain`, its launch line, and the window-share budget) is **out of scope**: tasks A0, A9 and A10 are dropped, and A11 shrinks to budget routing, Settings and streaming on the API brain. `OctopodMCPServer` (A8) is built only if another feature needs it. Otherwise it is dropped too. Every assistant capability must work within the API caps, so prefer Haiku where it is enough and use prompt caching.
2. **Grants: yes,** within the limits of §7: created only by the owner, nothing granted by default, revocable, time-boxed, visible and audited, and never covering approval of a session's tool use. This amends binding rule 6 for owner-created grants only, so A16 is unblocked. The `CLAUDE.md` wording is the owner's to update.
3. **No user hooks in the brain.** This is moot with the API brain, and it stays the rule if a session brain is ever added.
4. **Briefings: daily at about 08:00 and weekly on Monday morning,** each as one quiet feed card that can be dismissed with one key. Both can be turned off in Settings.

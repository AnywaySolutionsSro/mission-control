# Session view, agent adapters, project pages and supervisor — design

Date: 2026-11-28. Extends `2026-11-27-mission-control-design.md` (the POC spec). Research
behind this document: `.superpowers/sdd/2026-11-28-session-view/research/{ui,claude-code,codex,supervisor}.md`.

## 1. Goal

Replace the raw terminal as the way you work with a session. Every session (Claude Code or
Codex) is shown and driven through a custom conversation interface in the **flat "layered
glass"** style; the raw terminal stays only as a fallback toggle. Add a **page per project**
and a **supervisor agent** that summarises projects, proposes ideas and discusses them with
you, within a usage budget.

## 2. Decisions (user, binding)

- Direction **A · Conversation**, style **A2 · Layered glass**
  (canvas https://claude.ai/artifact/K6s4AZbYx4ux4cdNQmACKF, page "A · Styles").
- **Flat look, no Apple Liquid Glass at all**: low-alpha fills, 1 px hairlines, soft shadow
  only on floating layers (Now card, composer). No lensing, refraction, specular highlights,
  bevels, morphing. **The whole app goes flat** (sidebar, toasts, sheets too).
- Palette: black/grey neutrals; blue only as accent (primary, selection, focus, working);
  amber = waiting on you; red = danger/deny/error; green = success/approve; Claude violet,
  Codex teal.
- **One Claude subscription and one Codex/ChatGPT subscription.** No API keys, no per-token
  billing. Anything that needs an API key is out.
- Build for **both Claude Code and Codex**, and for all session scenarios (§5).
- Nothing is pushed to the remote until the user is happy with the local version.
- Quality bar unchanged: 100% coverage, everything reviewed, security first.

## 3. Session view (A2, flat)

Layout (mockup `project/styles/Glass.dc.html`): slim **session rail** (initials tiles, amber dot
= waiting), **Now card** (progress ring from the plan, step chips, current step, Interrupt),
**conversation** (user bubbles right in accent tint, assistant bubbles left in `Layers.panel`,
tool calls grouped as icon **capsules** with a detail popover and diff view), **inline approval
card** (amber, same safety rules as the inbox: full detail before approve), **composer**
(Return sends, Shift-Return newline, slash suggestions, chips: agent/model, permission mode,
context %), header toggle **Conversation / Terminal** (⌘T).

States: loading, empty, unavailable (host can't serve the timeline → offer the terminal),
ended (read-only + Resume), disconnected (composer disabled).

Keyboard: list focus by default; `r`/⌘L composer; `j`/`k` turns; `a`/`d` this session's oldest
approval; Escape cancels, never interrupts (Interrupt = button or ⌘.). VoiceOver per ui.md §5.

Rendering rules: all transcript text is untrusted. Markdown is parsed once and cached, links
and images are neutralised (shown as text), code blocks monospaced with Copy. Long timelines
are windowed (last ~200 rows, "Show earlier", cap 5k per session).

## 4. Data path

Host → client: `watchTimeline(sessionId, after)` / `unwatchTimeline` and
`timeline(sessionId, items, reset)` (contract committed in `Sources/MCProtocol/Timeline.swift`).
The host reads each agent's conversation through an **agent adapter** and serves
`TimelineItem`s. Client → host input: `sendText` (multi-line must be delivered as one message),
`interrupt`, approvals as today.

### 4a. Agent adapters

One abstraction per agent: launch command, approval path, conversation source + parser,
input, interrupt, resume, status detection.

**Claude Code — user's choice: interactive terminal in tmux + transcript** (research:
claude-code.md). Subscription-safe; headless `-p` is a grey zone under Anthropic's terms for
apps, the Agent SDK needs an API key (both rejected).
- Launch: `claude --session-id <session uuid> --settings <app file> --permission-mode <mode>
  -- "<prompt>"` in tmux, env `CLAUDE_CODE_ENABLE_TODO_TOOLS=1` (TodoWrite on older versions; from
  2.1.332 the plan comes from TaskCreate/TaskUpdate, which need no variable).
- Content: tail `~/.claude/projects/<realpath(cwd) with every non-alphanumeric → "-">/<id>.jsonl`
  (appears after the first prompt; follow `transcript_path` from the SessionStart hook, which
  tracks `/clear`, fork and resume). Offset reader to `\n`, skip unparseable lines, re-read on
  truncation, per-line cap (lines reach ~2 MB), skip heavy record types before decoding.
- Mapping: one assistant record = one block → one item (id = record `uuid`); `tool_use` →
  running call keyed by `toolu_…`, its `tool_result` replaces it (succeeded/failed, duration,
  `structuredPatch` +/- counts); TodoWrite/Task* → plan; typed prompts → userMessage;
  `[Request interrupted by user]` → interrupted marker; thinking skipped; ANSI stripped,
  images as placeholders, `<persisted-output>` shown as a preview.
- Input: `send-keys -l` (single line) or `set-buffer` + `paste-buffer -p` (multi-line), then
  `Enter` separately after ~0.5 s; keystrokes serialized per session; `Escape` interrupts.
- Status: hook state machine (SessionStart, UserPromptSubmit, Pre/PostToolUse,
  PostToolUseFailure, PermissionRequest, Notification, Stop, StopFailure, SubagentStart/Stop,
  Pre/PostCompact, SessionEnd) + a `statusLine` command in our settings that reports model,
  context %, cost and the 5-hour / 7-day subscription limits.
- Blind dialogs: `capture-pane` pattern → keys table at launch and on stalls (trust folder:
  Down, Enter; bypass confirmation; resume prompt); no match → "needs terminal" + raw pane.

**Codex — user's choice: interactive TUI in tmux + per-session hooks + rollout tailing**
(research: codex.md), mirroring Claude. Runs on the ChatGPT login (verified).
- Launch: `codex` TUI with `-a on-request|never`, `--sandbox …`, `-c` per-session overrides
  (never edit the user's global config), `--` before the prompt. `--full-auto` no longer exists.
- Approvals: per-session hooks via `-c hooks.<Event>=[…]` (PermissionRequest, PreToolUse,
  Stop, SessionStart; our deny JSON verified). **Hook trust:** Codex runs a new hook only once
  the user has trusted it (stored in `~/.codex/config.toml`); keep the hook definition
  byte-identical so a one-time opt-in holds, and never use `--dangerously-bypass-hook-trust`.
- Session id / rollout path: not settable by flag; taken from the first hook
  (`session_id`, `transcript_path`). Rollouts: `~/.codex/sessions/Y/M/D/rollout-…-<uuid>.jsonl`,
  typed `item_completed` records (UserMessage, AgentMessage, CommandExecution, FileChange with
  `unified_diff`, McpToolCall, web search). No "started" records (running state from
  PreToolUse) and no plan records (Now card shows status only for Codex in v1).
- Dialogs: folder trust and hook review cannot be skipped and accepting them writes the
  user's global config, so they are **never auto-answered**: the session shows "needs
  terminal" and the user accepts in the raw pane. **Approvals only through the hook, never
  keystrokes** (keys can land in a hidden approval dialog as "always allow").
- Later: spike an app-server + `codex --remote` mode for plans and structured state.

## 5. Scenarios every adapter must handle

New session with/without prompt; resumed conversation (`Resume` in New Session and on an ended
session); session ended normally / by `/exit` / crashed / tmux closed; waiting on approval;
bypass and accept-edits modes; subagents (sidechains); compaction; interrupt mid-tool; huge
tool output; binary/image content; first-run dialogs (trust folder, browser, bypass confirm);
host restart while sessions run; client reconnect (`after` replay); laptop client over SSH.

## 5a. Session lifecycle from anywhere (user requirements)

- **Agent choice** in New Session: Claude preselected; when both Claude and Codex are
  installed a choice is shown, Claude default; the default is configurable in Settings.
- **Model and effort:** primarily changeable **in open sessions** (composer chips → the CLI's
  own command, confirmed by the session's live status); **optionally** at session creation
  (collapsed by default, defaults from Settings per agent).
- **Login expiry** (Claude `/login`, Codex login) detected and fixable from the MacBook: the
  session shows "Login required", the app shows the login link/code, the user completes it in
  the MacBook's browser and pastes the code back.
- **Restart / update** from the MacBook: "Restart session" = end + resume the same
  conversation; update the CLI from the app.
- **Resume** a saved conversation (New Session option, and on an ended session).

## 6. Project page

Per project: header (name, path, branch), its sessions (live status, agent, mode, open/resume),
**project summary** (from git, sessions, recent work), and the **supervisor's ideas and
opinions** as cards (accept → prefilled New Session, dismiss, discuss) plus a per-project
discussion thread with the supervisor.

## 7. Supervisor and usage budget

Read-and-propose only: never acts on a project without the user's approval.

**User's choice: the supervisor alone uses an Anthropic API key** (Ultra-linked Console) and
spends only the plan's **$200/month "API credit (Ultra)"**, with an in-app hard cap (default
cap $200, warn $160, hard stop $190, period from the user's billing day). Work sessions stay
on the subscription.

**It calls the Messages API directly, never Claude Code:** the Console shows the Ultra credit
applies to "Agent SDK, API, Batch API, Playground, Managed Agents" but not Claude Code, whose
API-key usage bills purchased credits (the user was charged beyond $200 that way before). The
host runs its own read-only tool loop (read file, list dir, search) confined to the project
(realpath, no symlink escapes, sensitive files refused, byte caps), plus pre-gathered context
(git log, branch, session titles). Cost per request from `usage` × a documented price table
+ 5 % margin, reserved before each request; billing/credit errors stop the supervisor.
Models: Haiku for summaries, Sonnet for ideas and chat. The API key lives in the Keychain on
the host and never crosses the control socket. Recommended backstops in the Console: no card,
auto-reload off, a workspace spend limit.

## 7a. Artifacts (today)

Per session (and project): files the session created or changed (untracked/modified in git),
typical build outputs (`build/`, `dist/`, `.app`, `.dmg`, `.pkg`, `.zip`, `.ipa`, `.apk`),
files the user pins, and links to claude.ai artifacts mentioned in the conversation. Preview
HTML (sandboxed, no network), PDF and images in the app; download anything to the MacBook.
App bundles (directories) are packed with `ditto` on the Studio and unpacked on the laptop,
signatures preserved. Transfer over the existing SSH connection with progress and resume.
Only files inside the session's project are served (same file-identity rules as the rules
engine: realpath, no symlink escapes, sensitive files refused).

## 7b. Port forwarding (today)

Detect dev servers listening per session (ports opened by the session's process tree on
localhost), list them on the session/project page, and forward one to the laptop's localhost
over the existing SSH connection in one click (same port when free, else the next free one),
laptop-only binding, never `0.0.0.0`; open in the browser; stop forwarding.

## 7c. Ship (today, with the user's go-ahead at each step)

Rename the GitHub repository, update the pinned feed URL and repo references; push the branch
and open a PR with the merge-gate label; merge → signed release; install on both Macs. Nothing
is pushed or renamed without the user's explicit go-ahead right before.

## 8. Non-goals (now)

Codex model routing, phone app.

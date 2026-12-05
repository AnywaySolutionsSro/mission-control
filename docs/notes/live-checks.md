# Live checks at install time

The structured-sessions work left facts that only the real CLIs and the running app can
show. This is the list the owner walks, in order, when a build is installed. Each item says
what to run or click, what to look at, and when it passes.

Record each result (pass, fail, or what was found) in the install's PR description. A fail
or a surprising answer becomes a task; it is not fixed here.

## Ground rules

- Use a throwaway git repository (`git init` in a new folder) for every session below,
  never a real project. Call it the *scratch repo*.
- **No global config edits.** Hooks, skills, MCP servers and plugins for a check go in the
  scratch repo (`.claude/settings.json`, `.claude/skills/`, `.mcp.json` there) or are passed
  with `--plugin-dir` to a hand-run `claude`. The only global write is 2.1, which says how
  to back it up and undo it.
- **md5 before and after.** Record `md5 -q ~/.claude/settings.json ~/.codex/config.toml`
  before the walk and compare after it. Step 0.3's live smoke does the same for its turns.
- **Reading the wire.** A session's lines are in its broker's folder,
  `~/Library/Application Support/Octopod/agents/<session id>/` (the newest folder there is the
  session just started), one Base64 line per record:
  - `journal-*.jsonl`: every line that matters to a restore;
  - `stream-*.jsonl`: the streamed pieces (`stream_event` and other ephemeral lines);
  - `pinned-*.jsonl`: a copy of the handshake.

  Decode one file with:

  ```sh
  python3 -I -c 'import base64,json,sys; [print(r["seq"], r.get("dir"), base64.b64decode(r.get("line","")).decode()) for r in map(json.loads, open(sys.argv[1]))]' <file>
  ```

  `in` is what the agent wrote, `out` what Octopod wrote. These files can hold account
  details: read them, never commit them.

## 0. Before the walk

| # | Run or click | Look at | Pass |
|---|---|---|---|
| 0.1 | `scripts/build-app.sh` (runs the gate, then builds and launch-checks the bundle) | Its last lines | It ends without error |
| 0.2 | `scripts/e2e.sh` against the new bundle (D2: build-app, then e2e against the bundle) | The `PASS` lines | Every case passes, including "the bundle holds only the app and its helpers"; no `mc-hook` in `build/Octopod.app/Contents/MacOS`; `tmux -L mission-control ls` lists the same windows as before the run |
| 0.3 | `OCTOPOD_LIVE=1 scripts/live-smoke.sh` | Its `PASS` lines and the output folder it names | One Haiku turn, one Codex read-only turn, both config files unchanged |
| 0.4 | `claude --version`, `codex --version` | The versions | Claude 2.1.332 or newer; Codex 0.172.x. Note both in the PR |

## 1. Claude CLI

Each item runs in a Claude session in the scratch repo, started from Octopod unless it says
otherwise, then reads the journal. *By hand* means a `claude -p` stream-json process started
in the scratch repo with the launch line in
[session-engine-structured.md](../technical/session-engine-structured.md#claude-launch-and-wire-codec),
fed JSON lines on stdin (send `initialize` first).

| # | Run or click | Look at | Pass, or what to record |
|---|---|---|---|
| 1.1 | Send a message that gets a streamed reply | The `stream_event` lines of that reply in `stream-*.jsonl`, and its `assistant` line in `journal-*.jsonl` (the handshake before it is in `pinned-*.jsonl`) | The stream's message id (`message_start`'s `message.id`, and any `api_message_id`) equals the `assistant` line's `message.id`: one item id for the streamed and the final text |
| 1.2 | Add a hook that fails (`exit 1`) to the scratch repo's `.claude/settings.json`, send a message | The `hook_started` / `hook_response` lines | `hook_response` carries `outcome` and `exit_code` as `ClaudeWire` reads them; the session shows the "hook failed" warning, never the hook's output. Remove the hook after |
| 1.3 | **API-key window.** Never with the live app's data folder or the real `~/.claude`. (a) Make a throwaway Claude folder, sign in there once with `CLAUDE_CONFIG_DIR=<it> claude auth login` (subscription), and give its `settings.json` an `env` `ANTHROPIC_API_KEY` with a dummy value (or an `apiKeyHelper` that prints one); never a real key. (b) Make a second, empty host root and write its `config.json` as `scripts/e2e.sh`'s `write_config` does, naming the real `claude`, the scratch repo as the one project, and `tmux`. (c) Start a second host on it: `CLAUDE_CONFIG_DIR=<it> MC_HOST_ROOT=<root> MC_TMUX_SERVER=octopod-livecheck MC_INITIATIVE=off /Applications/Octopod.app/Contents/MacOS/Octopod --host-only`. (d) Drive `<root>/control.sock` with `nc -U` as the e2e does: `hello`, then `startSession` in the scratch repo. (e) Clean up in this order, so no real `claude` keeps running: send `retire` for the session and wait for its `sessionRemoved`; stop that host with Ctrl-C; find that root's broker with `pgrep -f "octopod-agentd --session <session id> --data-root"` (its `--data-root` must be `<root>`), note the pid, `kill` it and check it is gone; `tmux -L octopod-livecheck kill-server`; only then delete both folders | The journal from the first line on, and the account dashboard | Record whether any API request or tool start happens before the first `system/init`, and that Octopod stops the session at `initialize` (`apiKeySource` / `account` check). Never put a key in the real settings |
| 1.4 | Ask for a tool that needs approval; answer its `can_use_tool` by hand with a `control_response` of subtype `error` | What the CLI does next | Record: the turn fails, the tool is denied, or the CLI waits |
| 1.5 | Approve an ordinary tool use in Octopod | The tool's `tool_result` and the mapped row | Record whether `updatedInput` on every allow makes the CLI report `userModified: true`. Pass when it is false for an unchanged input |
| 1.6 | Plan mode: ask for a plan, approve it on the card | The `control_response` Octopod wrote (no `planFilePath` in `updatedInput`) and the CLI's next lines | The CLI accepts the allow and leaves plan mode |
| 1.7 | By hand: after `initialize`, send `get_settings` before any user line | Its reply | Record what it returns, the API-key source in particular |
| 1.8 | Record the reply shapes C4 read from the schema: run each from the app in a session of the scratch repo and keep one reply each: `file_suggestions` (type `@`), `mcp_status` (MCP panel; the server is in the scratch repo's `.mcp.json`), `rewind_files` (Rewind), `get_context_usage` (context meter), `get_usage` (usage), `get_settings`, rules (`list_permission_rules`), hooks (`get_hooks_listing`; the hook of 1.2), task output (`get_task_output` of a background task), `reload_plugins`, and a `commands_changed` (add a skill to the scratch repo's `.claude/skills/` while the session runs) | Each reply in the journal | Each decodes as the matching `agentscript` fixture expects; differences are recorded field by field |
| 1.9 | Send `/compact`, then `/clear`, as messages | The user lines Octopod wrote and the CLI's answer | `/compact` compacts; after `/clear` the next `system/init` names a new conversation and Octopod follows it |
| 1.10 | In the scratch repo, edit a file through the agent, then Rewind with the dry run first | The `rewind_files` request with `dry_run` and its reply, then the real one | The dry run changes no file (check with `git status`); only the real rewind restores it |
| 1.11 | By hand, with `--plugin-dir <scratch repo>/plugin`: a plugin there declares a command named like a built-in with `builtin: true`. Nothing is installed | The `initialize` reply's commands list | The plugin cannot mark its command built-in: it shows as a plugin command |
| 1.12 | Run a subagent on another model: an agent in the scratch repo's `.claude/agents/` whose `model:` differs from the session's, named with `@` | The context meter and `task_progress` lines | Record how the context share is reported for the subagent |
| 1.13 | Mention the agent of 1.12 in the composer as `@name`, then as `@agent-name` | Which form the CLI treats as an agent mention | Record the form; the U2 palette and U3 picker insert `@name`, so a fail here is a task |
| 1.14 | `/Compact` and `/CLEAR` (other case) as messages | Whether the CLI runs them | Record. If the CLI matches case-insensitively, the refusal list must compare that way too (Z0 audit M-9) |
| 1.15 | Run a foreground subagent, then a background one | `task_progress` `usage.total_tokens`, and the result's `tool_use_result.totalTokens` | Both fields are there with these names, as `claude/lines-subagents.jsonl` assumes |
| 1.16 | Compare `ConfigValidity.knownHookEvents` (Claude) with the hook events the installed CLI documents | The two lists | Same set, or the difference is recorded |
| 1.17 | Sign-in: Settings, Agents, Claude, **Open sign-in in terminal** | The terminal window it opens | `claude auth login` runs; record whether it signs in with the subscription without `--claudeai` |
| 1.18 | (USG1) In the scratch repo, send a message to a Claude session; then, by hand, send `initialize` and `get_usage` with no message | The `rate_limit_event` lines in `journal-*.jsonl`, and the `get_usage` answer | Record every key of `unifiedWindows` and of `rate_limits`, with the scale of `utilization` in each (0…1 or 0…100). Pass when the five-hour, weekly and every per-model weekly window (for example `seven_day_fable`, `seven_day_opus`) appear under names `ClaudeWindows.parse` reads, and `get_usage` utilization is a percent. Record any key that is not a model (Octopod skips `oauth`, `cowork`, `overage` and `extra` suffixes) |
| 1.19 | (USG1) By hand, in an empty folder: `claude -p --input-format stream-json --output-format stream-json --verbose`, then `initialize`, `get_usage`, and close stdin. Then in the app, click **Refresh** on the Usage card | The lines before the answers, `~/.claude/projects/` (the entry for the empty folder, and for the app's `usage-probe` folder after Refresh), `claude --help`, the account's usage page | Record whether the SessionStart hooks and user MCP servers start (the recorded handshake says the hooks do), whether a transcript file is written with no message sent and where, whether `claude --help` lists a print-mode flag that turns session persistence off (Octopod passes none today), that no usage is counted, and check `~/.claude.json` and `~/.claude/projects/` for an entry for the probe folder (`usage-probe/claude` in the app's data folder): there must be at most one, however often Refresh is clicked |
| 1.20 | (USG1) While Claude runs on extra usage, or after a one-off reset | `rate_limit_info` (`isUsingOverage`, `overageStatus`, `overageDisabledReason`, `overageEnabled`) and `get_usage` | Record any field that announces a reset, credit, bonus or promotion, its exact wording, and any control request that claims one. Octopod shows only `isUsingOverage` ("using extra usage") today |

## 2. Codex CLI

Codex 0.172. Sessions in the scratch repo unless an item says otherwise.

| # | Run or click | Look at | Pass, or what to record |
|---|---|---|---|
| 2.1 | **Trust lookup.** This is the walk's one global write: trusting a folder makes Codex add a `[projects."<path>"]` table to `~/.codex/config.toml`. Record its md5 and copy it to `~/.codex/config.toml.octopod-backup` first. Trust the scratch repo once in a Codex terminal there, then start Octopod sessions in: the repo, a subfolder of it, and a git worktree of it. After the check, delete exactly that `[projects."<scratch repo>"]` table (or put the backup back if nothing else changed), check the md5 equals the one recorded, and delete the backup | Each session's `config/read` reply and its read-only/workspace-write load | Record which folders Codex treats as trusted (exact folder, the repository's root, worktrees). Octopod's rule (exact folder only) must never load writable where Codex does not trust |
| 2.2 | The same session's `config/read` with `includeLayers` | The `layers` list | Record which layer types come back (user, project, session flags, …) |
| 2.3 | Start a thread | `thread/start`'s reply | Record whether it reports `modelProvider`. If a user `model_provider` with `env_key` could bypass the subscription check, that is a task |
| 2.4 | `/compact` in a Codex session | The lines after `thread/compact/start` | Record whether `turn/started` comes |
| 2.5 | Send a message while a turn runs, without steering | Whether Codex takes the queued message by itself after the turn | Record |
| 2.6 | `/review` after a turn that ran under another policy | `review/start` and its turn | Record whether it keeps the last turn's policy |
| 2.7 | Fork a session, then resume the fork | `ps` for `codex app-server` processes | Only one process drives the thread. Record whether `thread/unsubscribe` (or another unload request) exists and what `app/list` returns; then turn Codex fork on and read apps (I3 review) |
| 2.8 | Look in the schema (`scripts/codex-schema.sh`) for a request that sets a thread's sandbox or approval policy without a turn | The schema | Record the method, if any: X1 would use it for `apply(.mode)` |
| 2.9 | Start a Codex subagent (spawn) | `thread/tokenUsage/updated` lines | Record whether the subagent thread's usage arrives on the parent connection |
| 2.10 | Compare `ConfigValidity.knownHookEvents` (Codex) with the installed CLI's hook events | The two lists | Same set, or the difference is recorded |
| 2.11 | From the MacBook, sign in to Codex through the app (the localhost callback goes through the port forward) | The sign-in sheet | Sign-in completes and the session starts |
| 2.12 | Slash commands in another case (`/Review`) | Whether Codex runs them | Record, as 1.14 |
| 2.13 | (USG1) Add a `SessionStart` hook that writes a file, and an MCP server, to a throwaway `CODEX_HOME`'s config. Run `codex app-server --disable hooks -c check_for_update_on_startup=false` with that `CODEX_HOME`, send `initialize`, `initialized`, `account/rateLimits/read`, close stdin. Repeat with `-c features.hooks=false` in place of `--disable hooks`, and once with `--disable not-a-feature`. Then, in the app with no Codex session, wait 5 minutes | The hook's file, the MCP server's process, the lines, the exit status, the host log | No hook runs and no MCP server starts with either form, and no thread is created; record whether `--disable not-a-feature` is refused (a non-zero exit) or ignored, and whether `-c features.hooks=false` is accepted. The app's probe ends within seconds and the Dashboard's Codex rows read "as of <1m ago". If a hook or MCP server does start, make Codex refresh-on-click like Claude |
| 2.15 | (CDX1) **Trust this folder in Codex.** A global write: record the md5 of `~/.codex/config.toml` and copy it to `~/.codex/config.toml.octopod-backup` first. Make a new scratch repo Codex has never seen. In the app: New session, that project, Codex, **Allow everything** | The note, then **Trust this folder in Codex…**, **Trust**; then `~/.codex/config.toml`, `~/.codex/sessions/` and the host log | The note says Codex doesn't trust the folder and **Start session** is off. After **Trust**, the file has exactly one new `[projects."<scratch repo>"]` table with `trust_level = "trusted"` and nothing else changed (diff against the backup); no new rollout under `~/.codex/sessions/`; no hook ran; **Allow everything** then starts. Record how long the trust took. Then delete exactly that table (or put the backup back), check the md5, delete the backup |
| 2.16 | (CDX1) The same as 2.15 from the MacBook | The Touch ID prompt | It names the folder; declining sends nothing. Record the prompt's words |
| 2.17 | (CDX1) Resume one of the scratch repo's Codex conversations from **Resume** in **Allow everything**, before trusting it | The panel | The same note and actions as 2.15; Rules engine resumes it read-only |
| 2.18 | (CDX1) MCP servers on a trust: add a harmless stdio MCP server whose command only touches a marker file (`/usr/bin/touch <scratch>/marker-user`) to the user config through `codex mcp add` (remove it after), and one in the scratch repo's `.codex/config.toml` touching `marker-project`. Then 2.15 on that repo | The two marker files, the host log | Record which markers appear during **Trust** (they are expected: the confirmation says Codex loads the folder's settings). If a per-thread `config: {"mcp_servers": {}}` on `thread/start` stops them in a hand-run app-server against a throwaway `CODEX_HOME`, record it: the probe could send it |
| 2.19 | (CDX1) A project that is a subfolder of a Git repository (add it by path), **Allow everything**, **Trust this folder in Codex…**, **Trust** | The note; `~/.codex/config.toml` | Refused with "This folder is inside the Git repository at …"; the file is unchanged. Record which key Codex would write for it (in a throwaway `CODEX_HOME`, by hand) |
| 2.20 | (CDX1) A project reached through a symbolic link (a link to a scratch repo, added by the link's path), **Trust** | The note; `~/.codex/config.toml` | Refused with "This folder's path goes through a link…"; the file is unchanged |
| 2.14 | (USG1) Codex's `account/rateLimits/read` answer, from a session's journal | `rateLimitResetCredits`, `rateLimitUpsell`, `rateLimitsByLimitId`, `ordinaryUsageAllowed` | Record their shape when not `null`, their exact wording, and whether an app-server method claims a reset credit. Octopod reads none of them today |

## 3. App UI walk

In the installed app, on the Studio and then on the MacBook where an item says so.

| # | Do | Look at | Pass |
|---|---|---|---|
| 3.1 | Open the command palette, click a row | The action | The clicked row runs, not the highlighted one |
| 3.2 | Open the shortcut overlay and any sheet with a text field | Focus | `KeyboardTakingField` / `KeyCatcherView` take first responder in the overlay: typing goes there |
| 3.3 | Open the review sheet, press Cmd-1 … Cmd-4 | Which tab or area moves | The review sheet's own Cmd-1…4 win over the area shortcuts |
| 3.4 | In the composer, type with an input method (Japanese or Pinyin), then click an `@` suggestion while composing | The composer's text | The composition is committed once, the suggestion inserted once, nothing lost |
| 3.5 | Run a Supervisor git card (a proposed git action) | The Git sheet | It opens and its confirmation is on top, not queued behind Done, within the two-minute token |
| 3.6 | In a long session, scroll up to read while a reply streams and rows arrive above. Do it three ways: a trackpad scroll, dragging the scroller thumb, and Page Up / Page Down (FLK18) | The row you read | It never moves, and "following" stays off until you return to the bottom. The synthetic tests cannot prove that real scrolls update the list's `ScrollPosition` |
| 3.7 | (Z2) With `OCTOPOD_PERF_STRICT=1` and Instruments, stream a reply with a 20–30 KB open code fence | The `timeline.apply` signpost and the frame rate | 60 fps |
| 3.8 | (Z2) Show earlier on set-aside rows | The rows | They load and keep their place |
| 3.9 | (Z2) Switch sessions; open the `@` list | The session-switch fade and the list's spring | Both animate (transitions pass through `.id` / `.padding`); with Reduce Motion on, neither does |
| 3.10 | (Z2) Watch removals and `.id` swaps; a card or hand-off bar that leaves | The leaving view | Transitions animate; a leaving card or bar is never clickable and never hides the composer |
| 3.11 | (Z2) VoiceOver through SessionView | The reading order of its regions | Record the order; it follows the screen from top to bottom |
| 3.12 | (Z2) The shortcut overlay by keys; ⌥⌘1…9 and ⌘] / ⌘[ from the composer and from the terminal | Scrolling and switching | The overlay scrolls by keys; each shortcut works from both places |
| 3.13 | Open a session in a terminal and return (the e2e covers the host side) | The window and the session | The TUI resumes the conversation; Return closes it and the session takes input again |
| 3.14 | (FEEL1) In a long session, scroll up to read. Hide and show the sessions list with the session header's list button, quickly and repeatedly; with Full Keyboard Access on, Tab through the window while the list is hidden; turn **Keep sidebar open** off and on, with the pointer on the sidebar and with ⌃⌘S; then drag the window's edge | The session, the composer, the titles and the focus | Both panels move at 60 fps without flicker; the composer slides sideways only and its right edge never moves; the row you read stays put (a followed conversation stays at the bottom); the text rewraps once: at the end when the session widens, at the start when it narrows, and no line is ever cut at the right edge; the sidebar's edge and the content move in step; no title is drawn cut under the sidebar; Tab never lands on a hidden list's row. With Reduce Motion on, everything switches at once. Live window resizing reflows the conversation without losing the row. Drag the window's edge narrower while the list is opening, and toggle the list twice quickly: no line is ever cut at the right edge |
| 3.25 | (FEEL3, FEEL4) On the MacBook Pro (120 Hz display) connected to the Studio, open a session with a long conversation (hundreds of rows, code blocks). Turn on **Settings › General › Troubleshooting › Performance diagnostics**, scroll the conversation up through its history and back down for 10 s on the trackpad, with the pointer over the bubbles, then turn diagnostics off. Repeat with an external mouse | Octopod's % CPU in Activity Monitor while scrolling, the motion, and the log: Settings shows its path under the switch (on the laptop `~/Library/Logs/Octopod/client-perf.log`), and **Show in Finder** selects it | Scrolling is smooth, as on the Studio, at under ~25% CPU. The log's lines say `display=120Hz` and show few `overBudget` frames, `minSizeTime` near 0 (the minimum is still asked, but measures nothing), no `bodies` of `sessionView`, `sessionHeader`, `gitChip`, `projectBadge`, `composer` or `sidebar`, and `sent` with no `watchTimeline`. Send the log either way |
| 3.26 | (LOOP1) With the app lock off on the MacBook (turn it back on afterwards), run `scripts/laptop-loop.sh --screen builtin` and `--screen external` from the Studio, with the pointer resting on the MacBook's screen in question | The printed table and `.build/laptop-loop/result-*.json` | Both screens pass: p95 within the budget (8.3 ms at 120 Hz, 16.7 ms at 60 Hz), under 5% of frames over budget, scroll CPU under 25%, and `pointerOverConversation` true at least once. Octopod is not running afterwards and `/Applications/Octopod.app` is the build that was tested |
| 3.24 | (FEEL2) On the MacBook connected to the Studio, open a session on the Sessions page and leave it idle for a minute with Activity Monitor open; then scroll the conversation and resize the window, and collapse and open the side panels. Then send a prompt and scroll while the reply streams. Repeat with an external mouse attached (classic scroll bars) and at a scaled display resolution | Octopod's % CPU and the motion | Idle: under ~5% CPU on the Sessions page, as on the other pages. Scrolling, resizing and the panels are as smooth as on the Studio, and stay smooth while a reply streams. If not, take a `sample` of the idle app (`sample Octopod 3 -file ~/Desktop/octopod-idle.txt`) |
| 3.23 | (USG1) With both agents installed, open the Dashboard and the sidebar | The Usage card and the sidebar meters | Every window each agent reports has a row with its reset and "as of"; the sidebar's Claude weekly and Codex weekly match the card's. Codex reads "not known yet" only until its 5-minute check answers; Claude reads it until a Claude session reports or you click **Refresh**. Sign out of an agent and in again: its rows read "not known yet" |
| 3.20 | (SWP1) On a trackpad, over Home's **Suggestions**, swipe a row right and left with two fingers, slowly past and short of a third of its width, and with a quick flick; do it with **Natural scrolling** on and then off | The row and the hint behind it | The row follows the fingers both ways; right shows the button's title and does what its click does (an **Update…** row only shows its command), left dismisses with **Undo**; short of the threshold it springs back; the trackpad taps once at the threshold; directions are the same with either setting |
| 3.21 | (SWP1) Scroll the **Suggestions** list up and down with the pointer over rows, including a slightly diagonal scroll, and let it coast. Then swipe a row right and let the momentum run, and swipe a row left past the threshold so it is dismissed (its row leaves at once) and let the momentum run. Also start a swipe on a row's **⋯** button and on a row half scrolled under the edge of the list | The list and the rows | Vertical and diagonal scrolls scroll the list and never move a row. After either swipe the list does not scroll or bounce with the momentum, even though the dismissed row (which swallowed it) is gone, and the next scroll works. Record whether a swipe started on the **⋯** button moves the row (AppKit may draw that button as its own view, which the row then does not claim). A swipe started over the part of a row hidden under the list's edge never moves it |
| 3.22 | (SWP1) Turn on **Reduce motion**, swipe a row short of the threshold; then hover a row and use VoiceOver's actions on it. Last, with the "Suggestion dismissed" toast over a row, swipe on the toast | The return, the tooltip, the actions, the row under the toast | The row returns without the spring; the tooltip names both swipes and their keys; VoiceOver offers the button's action and **Dismiss**; a swipe on the toast never moves the row under it |
| 3.27 | (LOCK1) On the MacBook, lock Octopod (sleep the Mac, wake it), let the Touch ID sheet come up by itself and press **Cancel**; then switch to another app and back | Whether the sheet comes back by itself after Cancel, and after the switch | After Cancel it does not come back (if it does, the system sheet makes the app resign active and `AppLock.appResignedActive` counted it as the user leaving: record it). After switching away and back it asks once |

## 4. Supervisor live streaming

| # | Run | Look at | Pass |
|---|---|---|---|
| 4.1 | `OCTOPOD_LIVE=1 OCTOPOD_GOLDENS_KEY=… scripts/supervisor-goldens.sh`, once (A17) | The rubric scores the script reports, and the results file it writes | The rubric thresholds the script reports are met. Commit the results file. This run is also A11's hand-run live smoke of the Supervisor streaming API |
| 4.2 | In the app, ask the Supervisor panel a question | The reply | Text streams in, and Stop ends it |

## 5. MCP servers (MCP1)

Use the scratch repo and a throwaway server: a stdio one that does nothing (`/usr/bin/true`),
or an HTTP test server you run yourself. A user-scope server is a global write: list the
servers with `claude mcp list` and `codex mcp list` before and after, and remove what the
walk added. The sign-in items need a real OAuth MCP server you own a test account for.

| # | Do | Look at | Pass, or what to record |
|---|---|---|---|
| 5.1 | Project page of the scratch repo, **MCP servers**, Claude | The list against `claude mcp list` and `claude mcp get <name>` in a terminal there | Same servers, scopes and states. Record how long the list takes with three servers (each `get` starts the server to check it) |
| 5.2 | Add a stdio server with one variable, **Show the command**, **Run** | The confirmation, then `claude mcp get` | The command is `claude mcp add-json -s local <name> -` with the value shown as `•••`; the server exists with the value. Record whether `add-json` from Octopod's environment is refused as "inside a Claude Code session" (it must not be: Octopod drops `CLAUDECODE`) |
| 5.3 | Edit that server, change only the program, leave the value empty | `claude mcp get` | The value is kept |
| 5.4 | Remove it | `claude mcp list` | Gone |
| 5.5 | The same three for Codex | `codex mcp list --json` | `codex mcp add` replaces a server of the same name, as the edit expects |
| 5.6 | A Claude session with an OAuth server that needs sign-in: **Sign in** in the sheet, on the Studio | The browser page, then the list | `mcp_authenticate` answers `authUrl`, `requiresUserAction`, `callbackExpected`, `callbackPort` (record the answer from the journal); after signing in the state turns **Connected** without a refresh |
| 5.7 | The same from the MacBook | The port forward and the page | The callback port is forwarded as one of the session's ports and the sign-in completes. Record if the relay refuses it |
| 5.8 | A Codex session, the same server | `mcpServer/oauth/login` and the page | As 5.6 |
| 5.9 | No session running: is there a way to sign in? | `claude mcp login <name>` and `codex mcp login <name> --no-browser` in a terminal, with `BROWSER` set to a script that prints | Record what each prints (the URL, a prompt for the callback URL) and whether it waits on a localhost port. Octopod signs in only through a running session today |
| 5.10 | Nothing to run: **never** run `claude mcp <subcommand> --help` | — | In 2.1.332 a subcommand's `--help` was read as a prompt and started a model turn. Octopod never passes `--help`; agents must not either |
| 5.11 | In a Claude session of the scratch repo, look at `mcp_status`'s answer in the journal, and at whether `claude mcp get` has a JSON or other lossless form (its help from the docs, not by running `--help`) | Whether a server's arguments come back as a list anywhere | Record it. Octopod reads Claude's arguments from `get`'s text today and makes the user check them on an edit |
| 5.12 | Edit a stdio server whose argument holds a space (`--msg "a b"`), confirm the flagged arguments as shown | `claude mcp get` after | The confirmation shows before and after; a wrong split is visible there before Run |
| 5.13 | Sign in from the MacBook with a page whose `callbackPort` (journal) differs from its `redirect_uri` port, if such a server exists | The panel | The page is refused ("can't show"), nothing is forwarded |
| 5.14 | (MCP2) On the Studio, a claude.ai connector that shows **Needs sign-in** (say `claude.ai Gmail`): in the sheet turn **Use in Octopod** off, then start a new Claude session in the scratch repo and send one message | The session's journal (`mcp_status`, `mcp_toggle`, the next `mcp_status`), the banner, the session's MCP panel | Right after the start the host asks `mcp_status` (record whether the CLI answers it before the first turn, and with which list); after the `system/init` there is one `mcp_toggle {serverName: "claude.ai Gmail", enabled: false}` answered with success, then `mcp_status` lists it `disabled`. The banner "MCP servers need you to sign in" no longer names it; the panel shows it dimmed, **Off in Octopod**. No browser page opens. Record what the CLI answers if the toggle is refused |
| 5.15 | (MCP2) With that session running, turn the switch back on, then off again; then **Don't ask for these** on another session's banner, **Undo**, and again without Undo | The journal and the banner | `mcp_toggle … enabled: true` then `false` in the running session; Undo sends nothing; the second time one `setMcpServersOff` reaches the host (host log: "turned off in Octopod") and every running session gets its toggles. `~/.claude.json` and `~/.claude/settings.json` are unchanged (compare their modification times) |
| 5.16 | (MCP3) In a throwaway sandbox (empty `HOME` and `CLAUDE_CONFIG_DIR` under the scratchpad, never the real home), drive one stream-json session by hand: `initialize`, then `mcp_toggle {serverName, enabled: false}` for a configured stdio server, then close stdin. Copy `~/.claude.json` and every `settings*.json` of that sandbox (user and project `.claude/`) before and compare with `cmp` after | `cmp` of each file, and a second session's `mcp_status` | Record whether the files are byte-identical and whether the second session starts with the server `disabled`. If Claude Code remembers the toggle (e.g. `disabledMcpServers` in `~/.claude.json`), change the manual, `docs/technical/mcp-servers.md` and `McpUseSwitch.help` to say so plainly |

## Not live checks

- Widen the F3 personal-data scan to `*.jsonl` and `*.json` when F3 merges (a code task).

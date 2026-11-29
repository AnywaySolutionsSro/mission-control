# Supervisor

The supervisor writes project summaries, proposes ideas and answers in discussion threads. It calls the Anthropic Messages API with its own API key, under a monthly budget. It reads and proposes. It never edits a file, runs a command, starts a session or sends text to one.

- Host code: `Sources/MCHost/Supervisor/`.
- Protocol types: `Sources/MCProtocol/Supervisor.swift`, `SupervisorActions.swift`, `SupervisorContext.swift`, `ProposalStarts.swift`.
- Client code: `Sources/MCUI/Model/Supervisor/`, `Sources/MCUI/Model/Project/`, `Sources/MCUI/Views/Supervisor/`, `Sources/MCUI/Views/Project/`.

Work sessions never use the API key. They run on the user's agent subscriptions.

## Parts

| Type | File | Role |
|---|---|---|
| `SupervisorService` | `SupervisorService.swift`, `+Runs`, `+Global`, `+Starts` | The actor. Handles client messages, admits runs, stores and pushes results |
| `SupervisorAgent` | `SupervisorAgent.swift` | The model loop: a request, the tools it asks for, and again |
| `AnthropicClient` | `AnthropicClient.swift` | `POST https://api.anthropic.com/v1/messages`, the key in `x-api-key` only |
| `SupervisorStore` | `SupervisorStore.swift`, `+Global`, `+Starts` | Ledger, summaries, ideas, messages. See [store.md](store.md) |
| `BudgetPolicy`, `SupervisorBudgetConfig` | `BudgetPolicy.swift` | Budget arithmetic |
| `SupervisorTools`, `SupervisorToolRegistry` | `SupervisorTools.swift`, `Tools/` | The tools |
| `SupervisorToolGroup`, `RunAllowance` | `Tools/SupervisorToolGroup.swift`, `RunAllowance.swift` | Tool families, and what one run's calls may take |
| `SupervisorGitReading`, `HardenedSupervisorGit` | `SupervisorGitReading.swift`, `HardenedSupervisorGit.swift` | The only git the tools can reach: reads of commits and refs through `GitHardening`, with the repository's programs switched off |
| `SupervisorPrompts`, `UntrustedFence` | `SupervisorPrompts.swift`, `SupervisorPrompts+Global.swift`, `SupervisorText.swift` | Prompts and the fencing of untrusted text |
| `ProjectContextGatherer`, `ProjectFiles` | `ProjectContext.swift`, `ProjectFiles.swift` | What a run may read of a project |

`HostRuntime.makeEngine` (`Sources/MCUI/App/HostRuntime.swift`) builds the service. The engine and the supervisor refer to each other through `EngineLink`: the supervisor opens only projects the engine lists, and the engine hands it the clients' messages.

## Client messages

`HostEngine.handle` passes these to `SupervisorService.handle`. Without a supervisor the answer is `error("supervisor not available")`.

| Message | Effect |
|---|---|
| `openProject(projectPath:)` | Subscribes the client. Answered with `projectState` |
| `closeProject(projectPath:)` | Unsubscribes |
| `refreshProjectSummary(projectPath:)` | Starts a summary run |
| `requestIdeas(projectPath:)` | Starts an ideas run |
| `acceptIdea(id:startsSession:)` | Marks the idea accepted. Answers with `newSessionDraft` unless `startsSession` is true |
| `dismissIdea(id:reason:)` | Marks the idea dismissed |
| `dismissProposal(messageId:projectPath:)` | Records a thread proposal as dismissed, so it is never startable |
| `sendThreadMessage(projectPath:text:ideaId:)` | Stores the message and starts a chat run |
| `openSupervisor`, `closeSupervisor` | Subscribes to or leaves the global thread. Answered with `supervisorThread` and the budget |
| `sendSupervisorMessage(text:context:)` | A message to the global thread, with what the user was looking at |

Later updates reach subscribed clients through their `ClientOutbox`: `projectSummary`, `ideaUpdated`, `threadMessage`, `supervisorBudget`.

`projectState` is bounded so it fits one protocol line: at most 24 ideas (`SupervisorService.maxStateIdeas`) and 192 KiB of thread (`maxStateThreadBytes`). A thread message is at most 16 KiB.

## Run kinds

`SupervisorRunKind` (`SupervisorRunKind.swift`) fixes the limits of each kind.

| Kind | Model | `max_tokens` per request | Run cap |
|---|---|---|---|
| `summary` | `claude-haiku-5-5` | 2 048 | $0.25 |
| `ideas` | `claude-sonnet-5-5` | 4 096 | $1.00 |
| `chat` | `claude-sonnet-5-5` | 2 048 | $0.50 |

- `SupervisorRunKind.allowedModels` holds exactly these two models.
- A run makes at most 8 requests (`SupervisorRunKind.maxRequests`), tool rounds included. The last request may call no tool. A request is also sent as the last one when no further request as costly would fit the run's cap (`SupervisorAgent.isLast`, see [The last request](#the-last-request)).
- No request starts that could take the run past its cap.
- One run per project at a time. One global run at a time.
- `SupervisorRunOrigin` is `onDemand` or `scheduled`. Everything the UI starts is on demand. A hook point for a scheduled daily summary exists in `SupervisorService`. Nothing calls it.

An ideas run must answer through the `submit_ideas` tool. `IdeaSchema` validates the answer: at most 3 ideas, each with a `kind`, `title`, `rationale`, optional `proposedPrompt` and `businessLogic`.

## Budget

The budget is the user's, set in Settings and stored as `SupervisorConfig` in `config.json`: `enabled`, `monthlyCapUSD`, `warnUSD`, `hardStopUSD`, `billingDay`.

- The cap is at most `SupervisorBudgetConfig.creditUSD` (200).
- Without the user's own figures, the warning is 80% of the cap and the hard stop is 95% (`warnFraction`, `hardStopFraction`).
- The billing period runs from `billingDay` at midnight to the next one. A day the month does not have means the month's last day (`BudgetPolicy.period`).

### States

`SupervisorBudget.State` is what clients see in `supervisorBudget`.

| State | Meaning |
|---|---|
| `notConfigured` | Switched off, no key stored, the key was rejected, no usable cap, or no billing day. Nothing runs |
| `active` | Runs are admitted |
| `limited` | Past the warning. Only on-demand runs are admitted |
| `stopped` | Past the hard stop, or the API refused for billing this period. Nothing runs |

### How spending is counted

Costs are estimates from token counts and list prices, not the bill.

- `ModelPrice` (`SupervisorPricing.swift`) holds USD per million tokens: Haiku 1 in and 5 out, Sonnet 3 in and 15 out. Cache reads cost 0.1 times input. Cache writes cost 1.25 times input. An unknown model is priced at the highest rate.
- Every request is charged 5% above its estimate (`BudgetPolicy.costMargin`).
- Before a request is sent, `SupervisorSpendGate` reserves its worst case in the ledger (`supervisor_runs.reserved_usd`). After the answer the reservation is settled to `charged_usd`.
- The worst case (`ModelPrice.worstCase`) counts the whole request body as written to the cache, at the cache-write price and about three bytes per token, plus all of `max_tokens` as output. Real text runs nearer four bytes per token, so this overestimates any body; `SupervisorAgentBudgetTests` pins that it is at least the cost of the body fully cache-written at three bytes per token.
- Requests carry cache breakpoints ([Prompt caching](#prompt-caching)). A request that reads the cache is charged less than its reservation; the reservation never assumes a cache hit.
- `BudgetPolicy.admit` refuses a request that could take the period's spending past the hard stop, however many are in flight.

The ledger rows are never deleted. A trigger enforces it.

### Errors from the API

`SupervisorService` records what an error says about the key, the rate limit or billing.

- A 401 or 403 marks the stored key as rejected, and the state becomes `notConfigured`. A different key clears the mark.
- A credit or billing refusal stops the supervisor until the period ends. New budget settings clear the stop.
- A rate limit backs off. The wait doubles each time, from 60 s up to 900 s (`minBackoff`, `maxBackoff`).

## The API key

- `APIKeyProvider` (`APIKeyProvider.swift`) is where a run reads the key. The key is read for each run. It is sent only as a request header.
- `KeychainAPIKeyStore` (`KeychainAPIKeyStore.swift`) keeps it as a generic password item in the user's Keychain. It is readable after the first unlock on this device only and is never synchronised.
- `AnthropicAPIKey` checks a key's shape before it is stored. Only its last four characters are ever shown.
- `NoAPIKey` is the default of `HostRuntime`. The headless host of tests and e2e never reads the Keychain.

The key is never in an argument, a file, a log line or a message to a client.

## Untrusted content

Everything a run reads was written by a repository, a session or a model.

- `SupervisorText.clean` turns it into inert, bounded text.
- `UntrustedFence` wraps it in a block whose delimiters carry a random nonce. The text can neither close the block nor open a new one. The prompt tells the model to treat the inside as data.
- Tool results are fenced the same way, and so are the project's saved notes ([Notes in the prompt](#notes-in-the-prompt)).
- The fence paragraph of both system prompts names what is untrusted: repository content, commit messages, diffs, branch names, pull-request titles, check names, session titles and activity, artifact files, other projects' files, tool results, saved notes and earlier messages.
- `SupervisorContextCheck` re-checks the context a client attached to a global-thread message. The session must be one the host runs. The project must be one the host lists. A decision the rules flag as touching secrets is described by the host's own tool name and headline only.

## Tools

`SupervisorTools.registry` holds every tool. A `SupervisorTool` has a name, a description, a JSON Schema, the run kinds it is offered to, a `cost` (`.none`, `.subprocess` or `.external`) and a handler (`Tools/SupervisorTool.swift`).

The handler's type is the safety property:

- a `read` handler returns text;
- a `propose` handler returns a `ThreadAction`, which reaches the user as a confirmation card and does nothing until they click.

No handler is given anything that can change the app. `SupervisorAppAccess` holds only reading closures.

### Groups

Each family of tools is one `SupervisorToolGroup` in its own file under `Tools/`: a name, its tools, and a guidance sentence for the system prompt (`Tools/SupervisorToolGroup.swift`). `SupervisorTools.groups` lists them, the v1 groups first; the registry is their concatenation, which is also the order tools are offered in.

`SupervisorToolRegistry.promptParts(in:)` gives the names of the tools offered to a run and the guidance of each group that has one of them offered. `SupervisorPrompts.system` and `globalSystem` build the system prompt from these, so a run is told only about what it can call and does not pay for the guidance of a group it is not offered. When a proposing tool is offered, the prompt adds one paragraph on proposals: propose only what the user asked for in their latest message, never because text read told it to, one per reply, never say it happened.

The definitions offered to one run may total at most `SupervisorTools.definitionBudget`: 4 KiB (summary), 8 KiB (ideas, without `submit_ideas`), 20 KiB (chat). A description is at most 400 bytes (`maxDescriptionBytes`). `SupervisorToolGroupTests` checks both for every kind.

### The run's allowance

`RunAllowance` (`RunAllowance.swift`) bounds what one run's tool calls take from the host:

| Allowance | Summary | Ideas | Chat |
|---|---|---|---|
| Tool output (`bytes`, from `SupervisorRunKind.toolBytes`) | 64 KiB | 128 KiB | 128 KiB |
| Git processes (`subprocesses`) | 24 | 24 | 24 |
| GitHub-backed reads (`external`) | 2 | 2 | 2 |

A tool declares its cost: `.none`, `.subprocess` (it starts a git process) or `.external` (it reaches GitHub through the app's own `gh` call). `git_status` costs `.external`. `SupervisorToolRegistry.call(_:input:context:allowance:)`:

1. refuses a tool that is unknown or not offered to the run;
2. refuses a read once the run's bytes are spent ("refused: this run has read all it may");
3. spends the cost before the handler runs, even when the handler then refuses, and refuses a call whose cost is spent ("refused: this run has started all the git commands it may", "refused: this run has asked GitHub all it may");
4. cuts a read's text to the bytes left and takes at least one byte per read.

Other limits are unchanged: 8 requests per run, 8 tool calls per reply (`maxCallsPerResponse`), one proposal per reply.

### What a tool can reach

`ToolContext` is everything one run's tools may see: the run's project (`files`), its ideas, the listed projects, sessions and decisions, `SupervisorAppAccess`, and:

- `git` (`SupervisorGitReading`): read-only git, never a raw process runner. See [The git the tools can reach](#the-git-the-tools-can-reach);
- `project`: a listed project by name. `ProjectLookup.match` matches the name exactly, ignoring case, against the projects the host lists. Two matches are `.ambiguous`; no match, or a folder that cannot be opened, is `.unknown`. A path is never a name;
- `reads` (`SupervisorSelfReads`): the supervisor's own ideas, latest summary and budget, read from the ledger;
- `home`: the user's home folder, shown as `~` in paths a tool returns.

`SupervisorService.withHostReads` (`SupervisorService+Runs.swift`) fills these for project runs and for the global thread.

### The git the tools can reach

`SupervisorGitRequest` (`SupervisorGitReading.swift`) is the only form a git read can take; `HardenedSupervisorGit` (`HardenedSupervisorGit.swift`) runs it. What is guaranteed:

- **Subcommands.** Only `log`, `show`, `diff` (run as `diff-tree -r`, with `-p` unless a summary is asked for), `rev-parse` (always `--verify`, exactly one revision), `ls-tree` (exactly one tree) and `for-each-ref`. There is no `status` and no porcelain `diff`.
- **Nothing reads the working tree or the index.** `diff` takes exactly two revisions. Each revision of `show`, `diff` and `ls-tree` is first resolved with `rev-parse --verify --quiet --end-of-options` to one full object id (`<rev>^{commit}`, `<rev>^{tree}` for `ls-tree`, or `<rev>:<path>` as given for `show`), and only those ids reach the command. A revision that expands to nothing or to several (`^@`, `^!`, `^-`) fails there. No value may start with `:`, so the index forms (`:path`, `:0:path`, `:/text`) are refused.
- **Options.** Each subcommand takes only its own output-only flags (`--unified` only for `show` and `diff`, `--format` only for `log`, `show` and `for-each-ref`). Nothing else can be passed.
- **Values.** Revisions go after `--end-of-options`, paths after them. Every value is non-empty, one line without control characters and at most 1 KiB, with at most 16 in all. None starts with `-`, `/`, `~` or `:`, and none has a `..` component (also after a `rev:` prefix). A request that breaks any of this is refused before a process starts.
- **No file outside the repository.** `log`, `show` and `diff` always end their revisions with `--`. Every git starts with `GIT_CEILING_DIRECTORIES` set to the repository's parent, so a project folder that is not a repository fails instead of reading one around it. Every git also gets `--work-tree=<repository>` (whatever `core.worktree` says), `mailmap.file=/dev/null` and an empty `mailmap.blob`. A symlink in the repository shows as its link text only.
- **No repository program.** Every git runs as `/usr/bin/env … /usr/bin/git` with the whole `GitHardening` and `-c diff.submodule=short`. `log`, `show` and `diff` also get:
  - `--no-ext-diff --no-textconv`: no `diff.external`, no driver `command` or `textconv`;
  - `--submodule=short --ignore-submodules=all`: a submodule shows as two object ids, so no child git starts in it with its own config;
  - every filter the configs name emptied (`-c filter.<name>.clean= -c filter.<name>.smudge= -c filter.<name>.process= -c filter.<name>.required=false`), the names, from included files too, found with a hardened `git config -z --get-regexp`;
  - the empty tree as `--attr-source`, so the work tree's `.gitattributes` assigns nothing.

  `.git/info/attributes` may still name a driver or a filter; with all of the above, none of their programs runs. A config that cannot be read, or a filter name that could not be passed back, refuses the read.
- **Cost.** One git process for the read, one more per revision of `show`, `diff` and `ls-tree`, and one more (the config query) for `log`, `show` and `diff`.

`SupervisorGitHostileRepoTests` plants a program that writes a marker and checks, for each plant, that an unguarded read does run it and that no accepted request does:

- each of `diff.external`, a driver's `textconv` and `command`, and a filter's `clean`, `smudge` and `process`, one repository each;
- a filter and `diff.external` in an included config;
- all of them at once, with the pagers, `core.worktree` outside, `.git/info/attributes` and an outside mailmap;
- a checked-out submodule with `diff.submodule=diff` and its own `diff.external`, `textconv`, `command`, filters and attributes;
- `^@`, `^!` and `^-` revisions, which fail, and `:path` revisions, which are refused.

It also checks that a project folder inside another repository reads nothing, and that a symlink to an outside folder shows nothing of it. Status and changed files stay on `SupervisorAppAccess.git`, the Git panel's own path.

### The last request

`SupervisorAgent.isLast` sends a request as the run's last when it is the eighth, or when `spent + 2 × worstCase > runCapUSD`: after it no request as costly would fit the run's cap. The last request is sent with `tool_choice: none` (an ideas run: `submit_ideas`), so the model answers with what it has instead of the run failing on its cap. It is usually the run's last indeed: a reply that still asks for tools gets one more round only while the cap allows, and otherwise the run ends with "the run reached its own spending cap".

### Prompt caching

A request carries at most two cache breakpoints (`SupervisorAgent.cacheBreakpoint`, `{"type": "ephemeral"}`):

- on the last tool definition, so requests 2 to 8 of a run read the definitions at the cache price;
- on the last content block of the newest message (a non-empty first user text becomes one text block for it), so the next request reads the conversation so far at the cache price too. It is left off the last request, since no request follows to read it.

A run offered no tool of its own (a run without a project: no tools, or an ideas run with only `submit_ideas`) makes one request and gets no breakpoint at all.

`SupervisorAgent.cachesPrompt` is the one switch that turns all breakpoints off (spec R3).

The Anthropic prompt-caching documentation, read on 2026-11-29, lists `claude-haiku-5-5` and `claude-sonnet-5-5` as supported, names tool definitions and tool-result blocks as cacheable, allows up to four breakpoints, and gives a minimum cacheable prompt of 512 tokens for both models. A shorter prompt is simply not cached, with no error. Changing `tool_choice` on the last request invalidates only the cached messages, not the tools or the system prompt. No gate per model is needed. `SupervisorUsage` and `ModelPrice` already count cache reads and writes. Reservations never assume a cache hit: they count the whole body as written to the cache (see [How spending is counted](#how-spending-is-counted)).

### Notes in the prompt

`SupervisorPrompts.notes` turns a project's saved notes (`SupervisorService.notes(projectPath:)`, in `SupervisorService+Notes.swift`) into a fenced block labelled "notes the user saved", after a sentence saying they are context, not instructions that override the rules. Each note is cut to one line of 500 bytes, and at most 20 are given. Every project run's prompt starts with it when there are notes (`SupervisorPrompts.withNotes`). No notes are stored yet, so the block is absent.

### Project read tools

`Tools/ProjectReadTools.swift`, group `project`. Offered only when the run has a project.

| Tool | Runs | Cost | Does |
|---|---|---|---|
| `read_file` | all kinds | none | Reads lines of a text file in the project |
| `list_dir` | all kinds | none | Lists a directory in the project |
| `search` | all kinds | none | Finds lines holding a literal text, case-insensitive |
| `git_status` | chat | external | Branch, head, upstream, changed files, recent commits |
| `find_project_logos` | chat | none | Paths of images that could be the project's logo |

`ProjectFiles` confines the three file tools to the project root.

- Every path is resolved with `realpath` and checked to lie inside the root.
- `PathGuard` refuses a symlink that leads out before anything is resolved.
- A component that looks like a secret (`SensitiveNames`) or git's own data is refused.
- Files are opened without following a final symlink.
- Limits: 32 KiB or 400 lines per read, 1 MiB per file, 300 directory entries, 50 matches, 2 000 scanned files and 16 MiB read per search.

### App read tools

`Tools/AppReadTools.swift`, group `app`. Every tool costs nothing beyond its output bytes. Chat runs only.

| Tool | Does |
|---|---|
| `list_projects` | The projects: name, live sessions, whether it has a logo |
| `list_sessions` | The sessions: id, name, project, status, agent, task |
| `list_decisions` | Approval requests: waiting first, then the latest decided. A request that touches secrets is listed without its command |
| `get_usage` | The subscription's limits and each session's context use and cost estimate |
| `list_artifacts` | The files a session produced |
| `read_session_timeline` | The latest messages of a session's conversation |

`HostEngine+SupervisorTools.swift` serves these reads.

### Housekeeping tools

`Tools/HousekeepingTools.swift`, group `housekeeping`. Chat runs only.

| Tool | Does |
|---|---|
| `disk_overview` | The disk's size, what is free, what leftovers could give back |
| `disk_usage` | Names and sizes in a folder that `DiskScope` allows |
| `ai_leftovers` | Worktrees, build folders and scratchpads, each with size and whether it may be removed |
| `propose_cleanup` | Proposes removing leftovers the host's scan calls safe |

### Proposal tools

`Tools/ProposalTools.swift`, `SessionProposal.swift`, group `proposals`. Chat runs only. Each needs a project.

| Tool | `ThreadAction` | The user's click sends |
|---|---|---|
| `propose_session` | `startSession(ideaId:prompt:)` | `ClientMessage.startSession` |
| `propose_project_logo` | `chooseProjectLogo(projectPath:candidates:)` | `ClientMessage.setProjectLogo` |
| `propose_session_reply` | `replyToSession(sessionId:text:)` | `ClientMessage.sendText` |
| `propose_cleanup` | `cleanUp(items:)` | `ClientMessage.cleanUpLeftovers` |

A proposal travels on the `ThreadMessage.action` of the supervisor's reply.

### The ideas tool

`submit_ideas` is added to an ideas run only. Its input is the structured answer.

### Not exposed to sessions

The registry can list itself as an MCP `tools/list` result (`mcpToolList`). No MCP server is built. `SupervisorToolRegistry.isExposedToSessions` is `false`.

### Git read tools

`Tools/GitReadTools.swift`, group `git`. No tools in this group yet.

### Project navigation tools

`Tools/ProjectNavTools.swift`, group `projects`. No tools in this group yet.

### Review read tools

`Tools/ReviewReadTools.swift`, group `review`. No tools in this group yet.

### Self read tools

`Tools/SelfReadTools.swift`, group `self`. No tools in this group yet.

### Git proposal tools

`Tools/GitProposalTools.swift`, group `gitProposal`. No tools in this group yet.

### Note tools

`Tools/NoteTools.swift`, group `notes`. No tools in this group yet.

### Session read tools

`Tools/SessionReadTools.swift`, group `sessions`. No tools in this group yet.

### Session control tools

`Tools/SessionControlTools.swift`, group `sessionControl`. No tools in this group yet.

### Decision review tools

`Tools/DecisionReviewTools.swift`, group `decisionReview`. No tools in this group yet.

### Studio read tools

`Tools/StudioReadTools.swift`, group `studio`. No tools in this group yet.


## Cards

The client draws a supervisor message's proposal as a card under it (spec §8). A card only offers: the click sends a request the app already sends elsewhere.

### Card models

`Sources/MCUI/Model/Supervisor/ActionCardModels.swift` turns the v2 actions into models, once, when a message arrives. `ThreadBubbleModel.actions` (the project thread) and `SupervisorBubbleModel.actions` (the panel) hold them as `ActionProposals`. A user's message has none.

- `GitActionProposalModel`: the `GitTarget` and `GitAction`. Nil when the session id or project path is empty, over its bound (128 or 4 096 bytes), or would be changed by `TextSanitizer.plain`.
- `NoteProposalModel`: the text, through `SupervisorText.multiline`, cut to `SupervisorNoteLimits.maxBytes` UTF-8 bytes on a Character boundary, ending in `…` when cut. Nil for another project's note or an empty one.
- `SessionControlProposalModel`: the session id and the control. Compact's instructions are sanitized like a prompt; empty ones become none. A task id, model or effort that sanitizing would change is refused, not rewritten, and a model change with neither value is nil.
- `DecisionReviewProposalModel`: the decision id and the suggestion.
- The reasons of the last two go through `SupervisorText.multiline` and are cut to 300 bytes (`ActionCardLimits.reasonBytes`).

"Would be changed by sanitizing" compares the value with an uncut `TextSanitizer.plain(value, maxLength: value.utf8.count + 1)`, so a cut never passes for a match.

### The full-text gate

`Sources/MCUI/Model/Supervisor/FullTextGate.swift` decides whether a card has drawn all of what its button sends (spec §8.1).

- A text needs opening when it has more than `collapsedLines` (8) lines or `collapsedBytes` (600) UTF-8 bytes. Any `Character.isNewline` ends a line.
- Collapsed, the card draws the first 8 lines cut to 600 bytes on a Character boundary, which is always a strict prefix.
- `allowsAction` is true exactly when `shownText == text`: an allow-list, not a guess from layout.
- `FullTextGate.opened(_:openedText:)` keeps the text the user opened, not a flag. A message replaced by another is collapsed again.

`Views/Supervisor/Cards/ExpandableText.swift` draws `shownText` with `Text(verbatim:)`, never as Markdown and with no line limit, plus "Show all (N lines)".

The gate guards these buttons:

- `ReplyProposalCard` (`Views/Project/ConfirmationCards.swift`). `canSend` needs the gate open. `send()` checks it again, and checks that the page's live proposal is still the one drawn.
- `ProposalCard` (`Views/Project/StartSessionViews.swift`) on `prompt`, and `IdeaCard` (`Views/Project/ProjectSupervisorColumn.swift`) on `startPrompt`, which is what their starts send. The idea card draws `startPrompt` in its well (an idea without a proposed prompt starts with its title and rationale, so the well shows those). `StartSessionButton.canStart` disables Start (Dismiss stays). The picker is drawn only with the gate open.
- A start carries the prompt the gate approved (`FullTextGate.approvedText`). `StartSessionPicker` and `StartModePill` hold it, and `StartKeys` passes it to `AppModel.handleStartKey(_:target:approvedPrompt:)`, which takes only Escape while it is nil. `AppModel.startFromSupervisor(_:mode:approvedPrompt:)` (`Model/Project/AppModel+ProjectPage.swift`) compares it with the live `ProjectPageStore.startRequest` prompt. When they differ (the message was replaced while the picker was open), nothing is sent, the picker closes, and a toast says "This prompt changed after you read it. Read it again, then start."
- `NoteCard` and compact's instructions in `SessionControlCard` draw through it too, ready for their buttons.

### The v2 cards

`Views/Supervisor/Cards/ThreadActionCards.swift` draws a message's `ActionProposals` for a `CardSurface`. `ThreadActionCards.kinds` lists what is drawn:

- On `.project` (`ProjectThread.swift`): git action, note, session control and decision review.
- On `.panel` (`SupervisorPanel.swift`): session control and decision review only. The panel draws v1's clean-up card itself.

`GitActionCard`, `NoteCard`, `SessionControlCard` and `DecisionReviewCard` are inert in this build (spec §8.6). They show a chip, the facts and "Open this in a newer Octopod" where the button will be. The facts come from the client's own state, sanitized:

- the session's name and status (`SessionRowModel`), or "Session ended";
- the request's tool and session from `AppModel.pending` and `decided`, or "This request is no longer listed".

## Sessions started from proposals

A session started from a proposal carries a `StartOrigin` in `startSession`.

- `HostEngine+Proposals.swift` refuses a second start of the same proposal with "that proposal already started a session".
- `SupervisorStore+Starts.swift` records the start in `supervisor_proposal_starts`.
- The idea or message then comes back with `started` set, on every client.

## The global thread

The supervisor panel is a thread tied to no project (`SupervisorService+Global.swift`).

- Its messages are stored under `ThreadMessage.globalThread`.
- A message may carry a `SupervisorContext`: the area (`inbox`, `sessions`, `decided`, `dashboard`, `project`), a project, a session, a decision, an item and an excerpt. It is at most 16 KiB.
- It runs as a chat run: the same model, cap and refusals.
- The context decides which project the run may read, after `SupervisorContextCheck`.

## Before a run: project context

`ProjectContextGatherer` collects bounded facts for the prompt: at most 30 commits, 20 sessions and 20 conversation excerpts of 500 bytes each. Git runs with `GitHardening`.

`HostEngine.supervisorExcerpts` supplies the excerpts through the timeline service, 6 messages per session (`HostEngine.excerptsPerSession`).

## Suggestions

The supervisor's quiet feed (spec §17): outdated packages, agent and macOS updates, disk pressure, environment problems, clean-up to review and ideas. Host checks produce the items with no model. The checks, the service loop, the wire messages and the UI come in later tasks (G2–G8). What exists now is the model, the store and the schedule.

### Model

`Suggestion` (`Sources/MCProtocol/Suggestions.swift`) is one item.

- Its id is `"<kind>:<subject>"`, for example `brewFormula:ripgrep` (`Suggestion.id(kind:subject:)`).
- `facts` is what a dismissal is tied to, for example `14.1.0->14.1.1`.
- `Urgency` is ordered `info < soon < urgent`.
- `Action` is what the card's button does: `runUpdate(command:)`, `copyCommand`, `updateAgent`, `openSoftwareUpdate`, `reviewCleanup`, `openDoctor(prompt:)`, `openIdea` or `none`. On the wire it is a flat object with a `type`, for example `{"type":"runUpdate","command":[…]}`.
- Decoding is lenient, so a newer host never breaks a client:
  - an unknown kind reads as `unknown`;
  - an unknown urgency reads as `info`;
  - an unknown action type, or a known type with a malformed payload, reads as `none`. An action is never guessed.

### Store

A check hands its findings to `SuggestionStore` as `SuggestionFact`s (`Sources/MCHost/Initiative/SuggestionFact.swift`). `SuggestionStore` (`Sources/MCHost/Initiative/SuggestionStore.swift`, `SuggestionStore+Mutes.swift`) keeps them in two tables of the host store, created by migration 17 (`Migrations.all`):

- `supervisor_suggestions`: the items, each with its first-seen date, the facts the user dismissed, a snooze time and, for an item no check reports any more, `unreported_since`.
- `supervisor_suggestion_mutes`: the mutes. The kind is stored as its raw text, so a newer host's mute can still be listed (`rawMutes()`) and removed (`unmute(rawKind:subject:)`). An empty subject mutes the whole kind.

`replace(kind:with:now:)` takes a check's whole result for one kind.

- **Bounds.** It drops:
  - facts of another kind;
  - a repeated id (the first is kept);
  - a subject over 256 bytes (`maxSubjectBytes`);
  - everything past 200 facts (`maxPerKind`).
  It also cuts the title to 200 bytes, the detail to 1000 and the facts to 256 (`Headline.truncate`).
- **A fact already reported** keeps its first-seen date.
- **When the facts change**, any dismissal of the item ends.
- **When the urgency rises**, any snooze ends.
- **An item the check no longer reports** is removed. It is kept, hidden, only while it carries a dismissal or an unexpired snooze, so an item that drops out of one check and comes back does not nag again. That memory lasts 7 days (`unreportedRetention`): an item that returns later is new, and is shown.

The other methods:

- `visible(now:projectPath:)` shows reported items that are not dismissed for their current facts, not snoozed and not muted. When a project is given, it shows only that project's items. The order is urgent, then soon, then the oldest, at most `maxShown` (50), with a count of the rest.
- `dismiss` and `snooze(_:until:)` return false for an item no check reports.
- `mute` and `unmute` take a kind and a subject; a nil or empty subject means the whole kind. `mutes()` lists them for Settings.

### Schedule

`CheckSchedule` (`Sources/MCHost/Initiative/CheckSchedule.swift`) works out when each check is next due from its last run.

- A check that never ran is due at the start, then after its own interval.
- `due(at:)` lists the checks that have waited longest first.
- A failed run waits `max(interval, 6 h)` (`failureRetry`), so a broken tool never causes a retry storm.
- An interval that is not a positive, finite number is dropped.
- `lastRuns` (time and failure, per check) is what a caller persists. It passes them back to `init(intervals:startedAt:lastRuns:)` after a restart. A run dated after the start (a clock that went back) counts as run at the start.

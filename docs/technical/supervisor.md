# Supervisor

The supervisor writes project summaries, proposes ideas and answers in discussion threads, through the Anthropic Messages API under a monthly budget. It reads and proposes. It never edits a file, runs a command, starts a session or sends text to one.

- Host code: `Sources/MCHost/Supervisor/`.
- Protocol types: `Sources/MCProtocol/Supervisor.swift`, `Sources/MCProtocol/SupervisorActions.swift`.

## Tools

`SupervisorTools.registry` holds every tool (`Sources/MCHost/Supervisor/SupervisorTools.swift`). A `SupervisorTool` has a name, a description, a JSON Schema, the run kinds it is offered to, a cost and a handler (`Tools/SupervisorTool.swift`).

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

- `runner`: the host's process runner (the context gatherer's), for git reads;
- `project`: a listed project by name. `ProjectLookup.match` matches the name exactly, ignoring case, against the projects the host lists. Two matches are `.ambiguous`; no match, or a folder that cannot be opened, is `.unknown`. A path is never a name;
- `reads` (`SupervisorSelfReads`): the supervisor's own ideas, latest summary and budget, read from the ledger;
- `home`: the user's home folder, shown as `~` in paths a tool returns.

`SupervisorService.withHostReads` (`SupervisorService+Runs.swift`) fills these for project runs and for the global thread.

### The last request

`SupervisorAgent.isLast` makes a request the run's last when it is the eighth, or when `spent + 2 × worstCase > runCapUSD`: after it no request as costly would fit the run's cap. The last request is sent with `tool_choice: none` (an ideas run: `submit_ideas`), so the model answers with what it has instead of the run failing on its cap.

### Prompt caching

Every request carries two cache breakpoints (`SupervisorAgent.cacheBreakpoint`, `{"type": "ephemeral"}`):

- on the last tool definition, so requests 2 to 8 of a run read the definitions at the cache price;
- on the last content block of the newest message (the first user text becomes one text block for it), so they read the conversation so far at the cache price too.

The Anthropic prompt-caching documentation, read on 2026-11-29, lists `claude-haiku-5-5` and `claude-sonnet-5-5` as supported, names tool definitions and tool-result blocks as cacheable, allows up to four breakpoints, and gives a minimum cacheable prompt of 512 tokens for both models. A shorter prompt is simply not cached, with no error. Changing `tool_choice` on the last request invalidates only the cached messages, not the tools or the system prompt. No gate per model is needed. `SupervisorUsage` and `ModelPrice` already count cache reads and writes, and reservations still assume the uncached worst case.

### Notes in the prompt

`SupervisorPrompts.notes` turns a project's saved notes (`SupervisorService.notes(projectPath:)`, in `SupervisorService+Notes.swift`) into a fenced block labelled "notes the user saved", after a sentence saying they are context, not instructions that override the rules. Each note is cut to one line of 500 bytes, and at most 20 are given. Every project run's prompt starts with it when there are notes (`SupervisorPrompts.withNotes`). No notes are stored yet, so the block is absent.

### Untrusted sources

The fence paragraph of both system prompts names what is untrusted: repository content, commit messages, diffs, branch names, pull-request titles, check names, session titles and activity, artifact files, other projects' files, tool results, saved notes and earlier messages.

### Project read tools

`Tools/ProjectReadTools.swift`, group `project`. Offered only when the run has a project.

| Tool | Runs | Cost | Does |
|---|---|---|---|
| `read_file` | all kinds | none | Reads lines of a text file in the project |
| `list_dir` | all kinds | none | Lists a directory in the project |
| `search` | all kinds | none | Finds lines holding a literal text, case-insensitive |
| `git_status` | chat | external | Branch, head, upstream, changed files, recent commits |
| `find_project_logos` | chat | none | Paths of images that could be the project's logo |

### App read tools

`Tools/AppReadTools.swift`, group `app`. Chat runs only: `list_projects`, `list_sessions`, `list_decisions`, `get_usage`, `list_artifacts`, `read_session_timeline`.

### Proposal tools

`Tools/ProposalTools.swift`, group `proposals`. Chat runs in a project thread: `propose_session`, `propose_project_logo`, `propose_session_reply`.

### Housekeeping tools

`Tools/HousekeepingTools.swift`, group `housekeeping`. Chat runs only: `disk_overview`, `disk_usage`, `ai_leftovers`, and `propose_cleanup` (also from the panel).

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
